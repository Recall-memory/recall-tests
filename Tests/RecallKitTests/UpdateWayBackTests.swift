import Darwin
import Foundation
import RecallCore
import RecallStorage
import Security
import Testing
import os

@testable import RecallKit

private struct NoSpace: Error {}

func productsFolder() throws -> URL {
    var info = Dl_info()
    try #require(dladdr(#dsohandle, &info) != 0)
    var bundle = URL(fileURLWithPath: String(cString: try #require(info.dli_fname)))
    while bundle.pathComponents.count > 1, bundle.pathExtension != "xctest" {
        bundle.deleteLastPathComponent()
    }
    return bundle.deletingLastPathComponent()
}

private func startFrozen(_ program: URL, _ arguments: [String]) throws -> pid_t {
    var attributes: posix_spawnattr_t?
    var actions: posix_spawn_file_actions_t?
    try #require(posix_spawnattr_init(&attributes) == 0)
    defer { posix_spawnattr_destroy(&attributes) }
    try #require(posix_spawn_file_actions_init(&actions) == 0)
    defer { posix_spawn_file_actions_destroy(&actions) }
    let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT
    posix_spawnattr_setflags(&attributes, Int16(flags))
    for descriptor in 0...2 as ClosedRange<Int32> {
        posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
    }
    let all: [String] = [program.path] + arguments
    let words: [UnsafeMutablePointer<CChar>?] = all.map { strdup($0) } + [nil]
    defer { words.forEach { free($0) } }
    var pid: pid_t = 0
    try #require(posix_spawn(&pid, program.path, &actions, &attributes, words, environ) == 0)
    return pid
}

private final class Rig: @unchecked Sendable {
    let root: URL
    let data: URL
    let app: URL
    let clones = OSAllocatedUnfairLock(initialState: 0)
    let failingClone = OSAllocatedUnfairLock<Int?>(initialState: nil)

    init(version: String = "1.0.0", schema: Int = 10) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("way-back-" + UUID().uuidString.prefix(8), isDirectory: true)
        data = root.appendingPathComponent("data", isDirectory: true)
        app = root.appendingPathComponent("Applications/Recall.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: data,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("history".utf8).write(to: data.appendingPathComponent("recall.db"))
        try install(version: version, schema: schema)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func install(version: String, schema: Int = 10) throws {
        try? FileManager.default.removeItem(at: app)
        let programs = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleVersion": version, "RecallSchemaVersion": schema],
            format: .xml,
            options: 0
        ).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("program \(version)".utf8).write(to: programs.appendingPathComponent("RecallApp"))
    }

    var store: UpdateWayBack {
        UpdateWayBack(
            dataDirectory: data,
            seal: { bundle in
                var all = Data()
                for name in ["Contents/Info.plist", "Contents/MacOS/RecallApp"] {
                    all += try Data(contentsOf: bundle.appendingPathComponent(name))
                }
                return all
            },
            clone: { [clones, failingClone] source, target in
                let number = clones.withLock {
                    $0 += 1
                    return $0
                }
                if failingClone.withLock({ $0 }) == number {
                    try FileManager.default.createDirectory(
                        at: target,
                        withIntermediateDirectories: false
                    )
                    throw NoSpace()
                }
                try UpdateWayBack.copy(source, target)
            }
        )
    }

    func prepare(owner: Int32 = 10, hadLibrary: Bool = true) throws -> UpdateWayBack.Record {
        try store.prepare(
            bundle: app,
            owner: owner,
            hadLibrary: hadLibrary,
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        return try store.record()
    }

    func goBack(
        _ record: UpdateWayBack.Record,
        sawUpdate: Bool = true,
        beforeSwap: () throws -> Void = {}
    ) throws {
        try store.goBack(record, sawUpdate: sawUpdate, beforeSwap: beforeSwap)
    }

    var installed: String? { try? UpdateWayBack.facts(of: app).version }

    var program: String? {
        try? String(
            contentsOf: app.appendingPathComponent("Contents/MacOS/RecallApp"),
            encoding: .utf8
        )
    }

    var history: String? {
        try? String(contentsOf: data.appendingPathComponent("recall.db"), encoding: .utf8)
    }

    var leftovers: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? []).sorted()
    }
}

@Suite struct UpdateWayBackTests {
    @Test func putsThePreviousVersionBackWholeAndLeavesHistoryAlone() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")

        try rig.goBack(record)

        #expect(rig.installed == "1.0.0")
        #expect(rig.program == "program 1.0.0")
        #expect(rig.history == "history")
    }

    @Test func neverGoesBackOnceHistoryMayBeStoredDifferently() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0", schema: 11)

        #expect(throws: UpdateWayBack.Failure.historyChanged) { try rig.goBack(record) }
        #expect(rig.installed == "1.1.0")
        #expect(rig.history == "history")
    }

    @Test func treatsAnUnreadableVersionAsUnsafeToReplace() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try Data("broken".utf8).write(to: rig.app.appendingPathComponent("Contents/Info.plist"))

        #expect(throws: UpdateWayBack.Failure.historyChanged) { try rig.goBack(record) }
    }

    @Test func refusesACopyThatChangedAfterItWasSaved() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try Data("other".utf8).write(
            to: rig.store.copy.appendingPathComponent("Contents/MacOS/RecallApp")
        )
        try rig.install(version: "1.1.0")

        #expect(throws: UpdateWayBack.Failure.changed) { try rig.goBack(record) }
        #expect(rig.program == "program 1.1.0")
    }

    @Test func putsTheCopyBackWhenTheAppIsMissing() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try FileManager.default.removeItem(at: rig.app)

        #expect(throws: UpdateWayBack.Failure.historyChanged) { try rig.goBack(record) }
        #expect(rig.installed == nil)
        try rig.goBack(record, sawUpdate: false)

        #expect(rig.program == "program 1.0.0")
    }

    @Test func aFullDiskWhileSavingLeavesNoHalfCopy() throws {
        let rig = try Rig()
        rig.failingClone.withLock { $0 = 1 }

        #expect(throws: NoSpace.self) { _ = try rig.prepare() }
        #expect(rig.leftovers.isEmpty)
        #expect(rig.installed == "1.0.0")

        _ = try rig.prepare()
        #expect(rig.leftovers == ["Previous", "record.json"])
    }

    @Test func aFullDiskWhileGoingBackLeavesTheInstalledAppWhole() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")
        rig.failingClone.withLock { $0 = 2 }

        #expect(throws: NoSpace.self) { try rig.goBack(record) }
        #expect(rig.program == "program 1.1.0")

        try rig.goBack(record)
        #expect(rig.program == "program 1.0.0")
    }

    @Test func savesAgainOnlyWhenSomethingChanged() throws {
        let rig = try Rig()
        let first = try rig.prepare()
        #expect(try rig.prepare() == first)
        #expect(rig.clones.withLock { $0 } == 1)

        try rig.install(version: "1.0.1")
        #expect(try rig.prepare().version == "1.0.1")
        #expect(rig.leftovers == ["Previous", "record.json"])
    }

    @Test func refusesAFolderOthersCanChange() throws {
        let rig = try Rig()
        try FileManager.default.createDirectory(
            at: rig.store.folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o777]
        )
        chmod(rig.store.folder.path, 0o777)
        #expect(throws: UpdateWayBack.Failure.unavailable) { _ = try rig.prepare() }
    }

    @Test func refusesALinkedFolder() throws {
        let rig = try Rig()
        let elsewhere = rig.root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            at: rig.store.folder,
            withDestinationURL: elsewhere
        )
        #expect(throws: UpdateWayBack.Failure.unavailable) { _ = try rig.prepare() }
    }

    @Test func aDataFolderReachedThroughALinkStillWorks() throws {
        let rig = try Rig()
        let link = rig.root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.data)
        let store = UpdateWayBack(
            dataDirectory: link,
            seal: { try Data(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) },
            clone: UpdateWayBack.copy
        )
        try store.prepare(bundle: rig.app, owner: 10, hadLibrary: true, now: Date())
        #expect(try store.record().version == "1.0.0")
    }

    @Test func aCopyThatChangesOnItsWayBackIsNotInstalled() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")
        let store = UpdateWayBack(
            dataDirectory: rig.data,
            seal: rig.store.seal,
            clone: { source, target in
                try UpdateWayBack.copy(source, target)
                try Data("other".utf8).write(
                    to: target.appendingPathComponent("Contents/MacOS/RecallApp")
                )
            }
        )
        #expect(throws: UpdateWayBack.Failure.changed) {
            try store.goBack(record, sawUpdate: true) {}
        }
        #expect(rig.program == "program 1.1.0")
    }

    @Test(arguments: [1, 2])
    func aCopySwappedOutAtTheLastMomentIsNotLeftInPlace(check: Int) throws {
        for missing in [false, true] {
            let rig = try Rig()
            let record = try rig.prepare()
            if missing {
                try FileManager.default.removeItem(at: rig.app)
            } else {
                try rig.install(version: "1.1.0")
            }
            let staged = OSAllocatedUnfairLock<URL?>(initialState: nil)
            let store = UpdateWayBack(
                dataDirectory: rig.data,
                seal: rig.store.seal,
                clone: { source, target in
                    staged.withLock { $0 = target }
                    try UpdateWayBack.copy(source, target)
                }
            )
            var checks = 0
            #expect(throws: UpdateWayBack.Failure.changed) {
                try store.goBack(record, sawUpdate: !missing) {
                    checks += 1
                    guard checks == check, let staged = staged.withLock({ $0 }) else { return }
                    try Data("other".utf8).write(
                        to: staged.appendingPathComponent("Contents/MacOS/RecallApp")
                    )
                }
            }
            #expect(checks == check)
            #expect(rig.program == (missing ? nil : "program 1.1.0"))
        }
    }

    @Test func theSignerRuleFollowsTheRunningProgram() throws {
        #expect(try UpdateWayBack.signerRule(anchored: errSecCSReqFailed, team: nil) == nil)
        #expect(try UpdateWayBack.signerRule(anchored: errSecCSUnsigned, team: nil) == nil)
        #expect(
            try UpdateWayBack.signerRule(anchored: errSecSuccess, team: "ABCDE12345")
                == UpdateWayBack.appRule(team: "ABCDE12345")
        )
        for team in [nil, "", "A\" or true", "Ａ"] as [String?] {
            #expect(throws: UpdateWayBack.Failure.unavailable) {
                _ = try UpdateWayBack.signerRule(anchored: errSecSuccess, team: team)
            }
        }
        #expect(throws: UpdateWayBack.Failure.unavailable) {
            _ = try UpdateWayBack.signerRule(anchored: errSecCSSignatureFailed, team: nil)
        }
    }

    @Test func aChangeOfHistoryJustBeforeTheSwapStopsIt() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")
        var checks = 0
        #expect(throws: UpdateWayBack.Failure.historyChanged) {
            try rig.goBack(record) {
                checks += 1
                if checks == 2 { try rig.install(version: "1.2.0", schema: 11) }
            }
        }
        #expect(rig.installed == "1.2.0")
    }

    @Test func aCopyNobodyWatchesIsRemovedAtTheNextStart() throws {
        let rig = try Rig()
        _ = try rig.prepare(owner: 99_999_998)
        try ProcessLock.updateGuard.held(in: rig.data) {
            rig.store.clearLeftover()
            #expect(rig.leftovers == ["Previous", "record.json"])
        }
        rig.store.clearLeftover()
        #expect(rig.leftovers.isEmpty)

        _ = try rig.prepare(owner: getpid())
        rig.store.clearLeftover()
        #expect(rig.leftovers == ["Previous", "record.json"])
    }

    @Test func aGuardThatHasNotReadItsCopyYetStillStartsAfterTheCleanup() throws {
        let rig = try Rig()
        _ = try rig.prepare(owner: 99_999_998)
        let products = try productsFolder()
        let programs = rig.store.command.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.copyItem(
            at: products.appendingPathComponent("RecallTestHelper"),
            to: rig.store.command
        )
        try manager.copyItem(
            at: products.appendingPathComponent("SQLCipher.framework"),
            to: programs.appendingPathComponent("SQLCipher.framework")
        )
        let go = rig.root.appendingPathComponent("go")
        try Data().write(to: go)
        let guardian = try startFrozen(
            rig.store.command,
            ["no-command", rig.data.path, rig.data.path, go.path]
        )

        rig.store.clearLeftover()
        #expect(rig.leftovers == ["Previous", "record.json"])
        #expect(UpdateWatch(dataDirectory: rig.data).isOn)

        kill(guardian, SIGCONT)
        var status: Int32 = 0
        #expect(waitpid(guardian, &status, 0) == guardian)
        #expect(status == 2 << 8, "the guard didn't get to its own code")
        #expect(!UpdateWatch(dataDirectory: rig.data).isOn)
        rig.store.clearLeftover()
        #expect(rig.leftovers.isEmpty)
    }

    @Test func theAppIsFoundAlthoughItsHelperIsNewer() throws {
        let rig = try Rig()
        let products = try productsFolder()
        let programs = rig.app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let program = programs.appendingPathComponent("RecallApp")
        let manager = FileManager.default
        try manager.removeItem(at: program)
        try manager.copyItem(at: products.appendingPathComponent("RecallTestHelper"), to: program)
        try manager.copyItem(
            at: products.appendingPathComponent("SQLCipher.framework"),
            to: programs.appendingPathComponent("SQLCipher.framework")
        )
        let real = try #require(realpath(rig.app.path, nil))
        defer { free(real) }
        let input = Pipe()
        let output = Pipe()
        let app = Process()
        app.executableURL = program
        app.arguments = ["start-itself"]
        app.standardInput = input
        app.standardOutput = output
        try app.run()
        defer {
            try? input.fileHandleForWriting.close()
            app.waitUntilExit()
        }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let helper = try #require(
            Int32(line.trimmingCharacters(in: .whitespacesAndNewlines)),
            "the program didn't start itself"
        )

        let platform = UpdateWayBackGuard.Platform.live(dataDirectory: rig.data)
        let found = try #require(platform.running(String(cString: real)))
        #expect(found.pid == app.processIdentifier)
        #expect(found.pid != helper)
    }

    @Test func theGuardOnlyUsesThePersonsOwnDataFolder() throws {
        let home = try #require(getpwuid(getuid())?.pointee.pw_dir)
        let folder = try #require(UpdateWayBackGuard.dataDirectory(environment: [:]))
        #expect(folder.path.hasPrefix(String(cString: home) + "/"))
        #expect(
            UpdateWayBackGuard.dataDirectory(environment: ["HOME": "/tmp/x"])?.path == folder.path
        )
        #expect(
            UpdateWayBackGuard.dataDirectory(environment: ["RECALL_DATA_DIR": "/tmp/x"]) == nil
        )
    }

    @Test func recognizesSparklesInstallerBeforeAndAfterTheSwap() {
        let app = "/Applications/Recall.app"
        let tool = "Sparkle.framework/Versions/B/Autoupdate"
        let cache =
            "/Users/me/Library/Caches/io.github.harsha0912.recall/org.sparkle-project.Sparkle"
        for path in [
            "\(app)/Contents/Frameworks/\(tool)",
            "\(cache)/Installation/x/Recall.app/Contents/Frameworks/\(tool)",
        ] {
            #expect(UpdateWayBackGuard.isInstaller(path, for: app))
        }
        for path in [
            "\(app)/Contents/MacOS/RecallApp",
            "/Applications/Other.app/Contents/Frameworks/\(tool)",
        ] {
            #expect(!UpdateWayBackGuard.isInstaller(path, for: app))
        }
    }

    @Test func onlyTheNewVersionCanEndTheWatch() throws {
        let rig = try Rig()
        let record = try rig.prepare(owner: 10)
        rig.store.dismiss(pid: 10)
        #expect(try rig.store.record() == record)
        rig.store.dismiss(pid: 11)
        #expect((try? rig.store.record()) == nil)
    }

    @Test func realSignaturesAreCheckedBeforeAndAfterCopying() throws {
        let rig = try Rig()
        #expect(throws: UpdateWayBack.Failure.invalidBundle) {
            _ = try UpdateWayBack.codeHash(of: rig.app)
        }
    }

    @Test func onlyAnAppFromTheSameSignerPasses() throws {
        let rig = try Rig()
        let program = rig.app.appendingPathComponent("Contents/MacOS/RecallApp")
        try FileManager.default.removeItem(at: program)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: program)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleVersion": "1.0.0",
                "RecallSchemaVersion": 10,
                "CFBundleExecutable": "RecallApp",
                "CFBundleIdentifier": "io.github.harsha0912.recall",
                "CFBundlePackageType": "APPL",
            ] as [String: Any],
            format: .xml,
            options: 0
        ).write(to: rig.app.appendingPathComponent("Contents/Info.plist"))
        let signing = Process()
        signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signing.arguments = ["--force", "--sign", "-", rig.app.path]
        signing.standardError = FileHandle.nullDevice
        try signing.run()
        signing.waitUntilExit()
        try #require(signing.terminationStatus == 0)

        #expect(try !UpdateWayBack.codeHash(of: rig.app, meeting: nil).isEmpty)
        let same = try UpdateWayBack.requirement("identifier \"io.github.harsha0912.recall\"")
        #expect(try !UpdateWayBack.codeHash(of: rig.app, meeting: same).isEmpty)
        let signer = try UpdateWayBack.requirement(UpdateWayBack.appRule(team: "ABCDE12345"))
        #expect(throws: UpdateWayBack.Failure.invalidBundle) {
            _ = try UpdateWayBack.codeHash(of: rig.app, meeting: signer)
        }
    }

    @Test func theOlderVersionGetsNoSettingForPrivateWindowsThatWasLeftOut() throws {
        let rig = try Rig()
        let config = ConfigFile.url(in: rig.data)
        try Data("{}".utf8).write(to: config)
        let record = try rig.prepare()
        try RecordChoiceFile.save(.privateWindowsLeftOut, in: rig.data)
        try ProcessLock.withConfigurationLock(in: rig.data) {
            try rig.store.settingsAreReadable(record)
        }

        try Data(#"{"recordPrivateWindows": true}"#.utf8).write(to: config)
        try ProcessLock.withConfigurationLock(in: rig.data) {
            #expect(throws: UpdateWayBack.Failure.inUse) {
                try rig.store.settingsAreReadable(record)
            }
        }
        try rig.store.settingsAreReadable(record)
        let settings = try UserSettings.decode(from: Data(contentsOf: config))
        #expect(settings.recordPrivateWindows == false)
    }

    @Test func aSettingSavedJustBeforeTheSwapStopsIt() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")
        var checks = 0
        #expect(throws: UpdateWayBack.Failure.settingsChanged) {
            try rig.goBack(record) {
                checks += 1
                guard checks == 2 else { return }
                try Data(#"{"paused":true,"laterChoice":true}"#.utf8).write(
                    to: rig.data.appendingPathComponent("control.json")
                )
            }
        }
        #expect(rig.installed == "1.1.0")
    }

    @Test func theStatusFieldTheGuardReadsKeepsItsName() throws {
        let rig = try Rig()
        var status = AppStatus(
            pid: 1,
            version: "1.0.0",
            accessibilityTrusted: true,
            state: .paused,
            writtenAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        status.databaseOpen = true
        status.keychainBlocked = true
        status.holdsUnsavedChoice = true
        let json =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
        #expect(json?["databaseOpen"] as? Bool == true)
        #expect(json?["keychainBlocked"] as? Bool == true)
        #expect(json?["holdsUnsavedChoice"] as? Bool == true)
        #expect(json?["pid"] as? Int == 1)
        #expect(json?["state"] as? String == "paused")
        #expect(AppStatus.State.error.rawValue == "error")
        try AppStatusFile.write(status, in: rig.data)
        let read = try #require(UpdateReportedStatus.read(in: rig.data))
        #expect(read.pid == 1 && read.databaseOpen && !read.failed)
        #expect(read.holdsUnsavedChoice)
        #expect(read.writtenAt == status.writtenAt)
    }
}

private final class World {
    var uptime: TimeInterval = 0
    var owner = true
    var status: UpdateReportedStatus?
    var process: Int32?
    var installing = false
    var opened: [TimeInterval] = []
    var stopped: [Int32] = []
    var told: [String] = []
    var stops = true
    var elsewhere = false
    var unsavedPause = false
    var own = Data()
    var ownBundle: URL?
    var events: [(TimeInterval, () -> Void)] = []
    var onOpen: () -> Void = {}

    func at(_ time: TimeInterval, _ work: @escaping () -> Void) { events.append((time, work)) }

    func start(_ pid: Int32, open: Bool? = nil, state: AppStatus.State = .paused) {
        process = pid
        guard let open else { return }
        report(pid, open: open, state: state)
    }

    func report(
        _ pid: Int32,
        open: Bool,
        state: AppStatus.State = .paused,
        keychain: Bool = false,
        unsaved: Bool = false,
        after: TimeInterval = 0
    ) {
        var next = AppStatus(
            pid: pid,
            version: "x",
            accessibilityTrusted: true,
            state: state,
            writtenAt: Date(timeIntervalSince1970: 1_800_000_000 + after)
        )
        next.databaseOpen = open
        next.keychainBlocked = keychain ? true : nil
        next.holdsUnsavedChoice = unsaved ? true : nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        status = (try? encoder.encode(next)).map {
            UpdateReportedStatus.read($0, changed: .distantPast)
        }
    }

    var platform: UpdateWayBackGuard.Platform {
        UpdateWayBackGuard.Platform(
            uptime: { self.uptime },
            pause: {
                self.uptime += 1
                let due = self.events.filter { $0.0 <= self.uptime }
                self.events.removeAll { $0.0 <= self.uptime }
                due.forEach { $0.1() }
            },
            ownBundle: { self.ownBundle },
            ownCode: { self.own },
            alive: { _, _ in self.owner },
            running: { _ in
                self.process.map { ($0, Date(timeIntervalSince1970: 1_800_000_000)) }
            },
            runningAnywhere: { self.process != nil || self.elsewhere },
            installing: { _ in self.installing },
            status: { self.status },
            unsavedPause: { self.unsavedPause },
            open: { _ in
                self.opened.append(self.uptime)
                self.onOpen()
            },
            stop: { pid, _ in
                self.stopped.append(pid)
                if self.stops { self.process = nil }
                return self.stops
            },
            tell: { self.told.append($0) },
            now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )
    }
}

@Suite struct UpdateWayBackGuardTests {
    private func update(_ rig: Rig, _ world: World, schema: Int = 10, start: (() -> Void)?) {
        world.at(5) {
            world.owner = false
            try? rig.install(version: "1.1.0", schema: schema)
        }
        if let start { world.at(7, start) }
    }

    private func run(_ rig: Rig, _ world: World) throws -> UpdateWayBack.Result? {
        let code = try rig.store.record().code
        world.own = code
        world.ownBundle = rig.store.copy
        return try UpdateWayBackGuard(store: rig.store, platform: world.platform)
            .run(expecting: code)
    }

    @Test func aVersionThatStartsIsLeftAloneAndTheCopyIsRemoved() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(rig.leftovers.isEmpty)
        #expect(world.opened.isEmpty && world.stopped.isEmpty)
    }

    @Test func aVersionThatCrashesTwiceGoesBackAndSaysSo() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)

        let result = try run(rig, world)

        #expect(result?.outcome == .wentBack)
        #expect(result?.failed == "1.1.0")
        #expect(rig.program == "program 1.0.0")
        #expect(rig.history == "history")
        #expect(world.opened.count == 4)
        #expect(world.told.count == 1)
        #expect(rig.store.result() == result)
        #expect(result?.line.contains("went back to 1.0.0") == true)
        #expect(rig.leftovers == ["result.json"])
    }

    @Test func aVersionThatCrashesSoonAfterOpeningItsLibraryGoesBack() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: true) }
        world.at(15) { world.process = nil }
        world.onOpen = {
            world.start(21, open: true)
            world.at(world.uptime + 5) { world.process = nil }
            world.onOpen = {}
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(rig.installed == "1.0.0")
    }

    @Test func aFrozenVersionIsStoppedBeforeGoingBack() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20) }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.stopped == [20])
        #expect(rig.installed == "1.0.0")
    }

    @Test(arguments: [2.0, 60.0])
    func aHelperLeftBehindByAFrozenVersionIsGivenSeconds(lasting: TimeInterval) throws {
        let rig = try Rig()
        let record = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20) }
        world.onOpen = { world.start(30, open: true) }
        var checked = world.platform
        checked.stop = { pid, _ in
            world.stopped.append(pid)
            world.process = 21
            world.at(world.uptime + lasting) { if world.process == 21 { world.process = nil } }
            return true
        }
        world.own = record.code
        world.ownBundle = rig.store.copy
        let result = try UpdateWayBackGuard(store: rig.store, platform: checked)
            .run(expecting: record.code)

        #expect(world.stopped.first == 20)
        #expect((result?.outcome == .wentBack) == (lasting < 5))
        #expect((rig.installed == "1.0.0") == (lasting < 5))
    }

    @Test func aHelperIsNeverTakenForTheAppAndTheAppIsNeverMissed() {
        let path = "/Applications/Recall.app/Contents/MacOS/RecallApp"
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func app(
            _ running: [Int32: String],
            parents: [Int32: Int32],
            among processes: [Int32]
        ) -> Int32? {
            UpdateWayBackGuard.app(
                at: path,
                among: processes,
                inspect: { running[$0].map { .running(path: $0, start: start) } ?? .unknown },
                parent: { parents[$0] }
            )?.pid
        }
        let both: [Int32: String] = [20: path, 21: path]
        #expect(app(both, parents: [20: 1, 21: 20], among: [21, 20]) == 20)
        #expect(app(both, parents: [20: 1, 21: 20], among: [20, 21]) == 20)
        #expect(app(both, parents: [20: 1, 21: 20], among: [21]) == 21)
        #expect(app([21: path], parents: [21: 20], among: [21]) == 21)
        #expect(app([21: path], parents: [21: 1], among: [21]) == 21)
        #expect(app([20: path], parents: [:], among: [20]) == 20)
        #expect(app([20: path, 9: "/usr/bin/open"], parents: [20: 9], among: [9, 20]) == 20)
        #expect(app([9: "/usr/bin/open"], parents: [:], among: [9]) == nil)
    }

    @Test func aFrozenVersionWithAHelperIsStoppedItself() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        let world = World()
        let path = record.app + "/Contents/MacOS/RecallApp"
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        update(rig, world) { world.start(20) }
        world.onOpen = { world.start(30, open: true) }
        var checked = world.platform
        checked.running = { _ in
            guard let app = world.process else { return nil }
            return UpdateWayBackGuard.app(
                at: path,
                among: [app + 1, app],
                inspect: { _ in .running(path: path, start: start) },
                parent: { $0 == app ? nil : app }
            )
        }
        world.own = record.code
        world.ownBundle = rig.store.copy
        let result = try UpdateWayBackGuard(store: rig.store, platform: checked)
            .run(expecting: record.code)

        #expect(world.stopped == [20])
        #expect(result?.outcome == .wentBack)
        #expect(rig.installed == "1.0.0")
        #expect(world.told.isEmpty)
    }

    @Test func goingBackIsCheckedAndQuietWhenItWorks() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        world.onOpen = { if rig.installed == "1.0.0" { world.start(30, open: true) } }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.opened.count == 2)
        #expect(world.told.isEmpty)
    }

    @Test func aVersionWaitingForAKeychainAnswerIsNeverReplaced() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: false, state: .paused) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty && world.told.isEmpty)
    }

    @Test func aBusyMacGetsMinutesBeforeSilenceCounts() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20) }
        world.at(280) { world.report(20, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
    }

    @Test(arguments: ["config.json", "control.json"])
    func aSettingTheOldVersionCannotReadKeepsItFromComingBack(file: String) throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        let url = rig.data.appendingPathComponent(file)
        world.at(6) { try? Data(#"{"newerKindOfHide":["com.example"]}"#.utf8).write(to: url) }

        #expect(try run(rig, world)?.outcome == .settingsChanged)
        #expect(rig.installed == "1.1.0")
        #expect(world.told.first?.contains("nothing is being recorded") == true)
    }

    @Test(arguments: [false, true])
    func goingBackWaitsForAMissingSettingsFile(runs: Bool) throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        let url = rig.data.appendingPathComponent("config.json")
        update(rig, world) { if runs { world.start(20, open: false, state: .error) } }
        world.at(6) {
            try? Data("{}".utf8).write(to: url)
            try? SettingsFileMark.keep(in: rig.data)
            try? FileManager.default.removeItem(at: url)
        }
        var toldBefore = -1
        world.at(5_000) {
            toldBefore = world.told.count
            #expect(world.stopped.isEmpty)
            try? Data("{}".utf8).write(to: url)
        }
        world.at(8_000) {
            #expect(world.stopped.isEmpty)
            world.process = nil
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.uptime > (runs ? 8_000 : 5_000) && toldBefore == (runs ? 0 : 1))
    }

    @Test func aSettingsFileThatVanishesJustBeforeTheSwapStopsIt() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        try rig.install(version: "1.1.0")
        let url = rig.data.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: url)
        try SettingsFileMark.keep(in: rig.data)
        var checks = 0
        #expect(throws: UpdateWayBack.Failure.inUse) {
            try rig.goBack(record) {
                checks += 1
                if checks == 2 { try FileManager.default.removeItem(at: url) }
            }
        }
        #expect(rig.installed == "1.1.0")
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewVersionThatNeverReportsIsReplacedOnceTheSettingsAreBack() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        let url = rig.data.appendingPathComponent("config.json")
        update(rig, world) { world.start(20) }
        world.at(6) {
            try? Data("{}".utf8).write(to: url)
            try? SettingsFileMark.keep(in: rig.data)
            try? FileManager.default.removeItem(at: url)
        }
        var toldBefore: [String] = []
        world.at(5_000) {
            toldBefore = world.told
            #expect(world.stopped.isEmpty)
            try? Data("{}".utf8).write(to: url)
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.stopped == [20] && world.uptime > 5_000)
        #expect(toldBefore == [UpdateWayBackGuard.settingsMissing])
    }

    @Test func aRecallThatStartsOnceTheSettingsAreBackEndsTheWatch() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        let url = rig.data.appendingPathComponent("config.json")
        update(rig, world) { world.start(20, open: false, state: .error) }
        world.at(6) {
            try? Data("{}".utf8).write(to: url)
            try? SettingsFileMark.keep(in: rig.data)
            try? FileManager.default.removeItem(at: url)
        }
        world.at(5_000) { try? Data("{}".utf8).write(to: url) }
        world.at(5_010) { world.report(20, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0" && world.told.isEmpty)
    }

    @Test func choicesMadeSinceTheUpdateSurviveGoingBack() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        let files = [
            "config.json":
                #"{"claudeHiddenBundleIDs":["com.example"],"excludedHosts":["a.example"]}"#,
            "control.json": #"{"paused":true}"#, "recall.db": "after a deletion",
        ]
        world.at(6) {
            for (name, text) in files {
                try? Data(text.utf8).write(to: rig.data.appendingPathComponent(name))
            }
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        for (name, text) in files {
            let url = rig.data.appendingPathComponent(name)
            #expect(try String(contentsOf: url, encoding: .utf8) == text)
        }
    }

    @Test func aRecordThatDoesNotMatchTheAppsOwnCheckIsRefused() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.ownBundle = rig.store.copy
        let guardian = UpdateWayBackGuard(store: rig.store, platform: world.platform)
        #expect(throws: UpdateWayBack.Failure.changed) {
            try guardian.run(expecting: Data("someone else".utf8))
        }
        world.own = Data("another app".utf8)
        let code = try rig.store.record().code
        #expect(throws: UpdateWayBack.Failure.changed) { try guardian.run(expecting: code) }
        #expect(world.opened.isEmpty)
    }

    @Test func aDeniedKeychainAnswerIsNotAFailedStart() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: false, state: .error, keychain: true)
        }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty && world.told.isEmpty)
    }

    @Test func movingTheNewVersionAwayNeverBringsTheOldOneBack() throws {
        for elsewhere in [true, false] {
            let rig = try Rig()
            _ = try rig.prepare()
            let world = World()
            world.elsewhere = elsewhere
            update(rig, world) { world.start(20, open: false, state: .starting) }
            world.at(12) {
                world.process = nil
                try? FileManager.default.removeItem(at: rig.app)
            }

            #expect(try run(rig, world) == nil)
            #expect(rig.installed == nil)
            #expect(world.opened.isEmpty)
            #expect(world.told.isEmpty == elsewhere)
        }
    }

    @Test func aCopyOpenedWhileGoingBackIsLeftRunning() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        let clones = rig.clones
        let platform = world.platform
        var opened = false
        var checked = platform
        checked.running = { app in
            if clones.withLock({ $0 }) == 2, !opened {
                opened = true
                world.start(40, open: true)
            }
            return platform.running(app)
        }
        world.own = record.code
        world.ownBundle = rig.store.copy
        let result = try UpdateWayBackGuard(store: rig.store, platform: checked)
            .run(expecting: record.code)

        #expect(opened)
        #expect(result == nil)
        #expect(rig.installed == "1.1.0")
        #expect(rig.store.result() == nil)
        #expect(world.stopped.isEmpty)
    }

    @Test func nothingIsStoppedOrReplacedWhenTheResultCannotBeSaved() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20) }
        world.at(50) {
            try? FileManager.default.createDirectory(
                at: rig.store.folder.appendingPathComponent("result.json/busy"),
                withIntermediateDirectories: true
            )
        }

        #expect(try run(rig, world)?.outcome == .couldNotGoBack)
        #expect(world.stopped.isEmpty)
        #expect(rig.installed == "1.1.0")
        #expect(world.told.count == 1)
    }

    @Test func quittingTheRestoredVersionIsRespected() throws {
        let rig = try Rig()
        _ = try rig.prepare(owner: 10)
        let world = World()
        update(rig, world, start: nil)
        world.onOpen = {
            guard rig.installed == "1.0.0" else { return }
            world.start(30, open: true)
            world.at(world.uptime + 5) {
                rig.store.dismiss(pid: 30)
                world.process = nil
            }
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.opened.count == 2)
        #expect(world.told.isEmpty)
        #expect(rig.leftovers == ["result.json"])
    }

    @Test func aFrozenVersionThatWillNotStopIsNeverReplaced() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.stops = false
        update(rig, world) { world.start(20) }

        #expect(try run(rig, world)?.outcome == .couldNotGoBack)
        #expect(rig.installed == "1.1.0")
        #expect(world.told.count == 1)
        #expect(rig.leftovers.contains("Previous"))
    }

    @Test func aVersionThatCannotOpenTheLibraryGoesBack() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: false, state: .error) }

        #expect(try run(rig, world)?.outcome == .wentBack)
    }

    @Test func aLibraryThatWasAlreadyUnavailableIsNotTheUpdatesFault() throws {
        let rig = try Rig()
        _ = try rig.prepare(hadLibrary: false)
        let world = World()
        update(rig, world) { world.start(20, open: false, state: .error) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty)
    }

    @Test func aLibraryLostAfterItOpenedIsNotTheUpdatesFault() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: true) }
        world.at(12) { world.report(20, open: false, state: .error) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
    }

    @Test func aSlowStartIsNeverInterrupted() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: false, state: .starting) }
        world.at(1_500) { world.report(20, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty)
    }

    @Test func changedHistoryKeepsTheNewVersionAndExplainsWhy() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, schema: 11, start: nil)

        let result = try run(rig, world)

        #expect(result?.outcome == .historyChanged)
        #expect(rig.installed == "1.1.0")
        #expect(world.opened.count == 1)
        #expect(world.told == [result?.line])
    }

    @Test func quittingTheNewVersionOnPurposeIsNotACrash() throws {
        let rig = try Rig()
        _ = try rig.prepare(owner: 10)
        let world = World()
        update(rig, world) { world.start(20, open: true) }
        world.at(12) {
            rig.store.dismiss(pid: 20)
            world.process = nil
        }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.isEmpty)
        #expect(rig.installed == "1.1.0")
        #expect(rig.leftovers.isEmpty)
    }

    @Test func quittingAfterAnUpdateThatFellThroughIsRespected() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.process = 10
        world.at(20) { try? rig.store.forgetCopy() }
        world.at(1_200) {
            world.owner = false
            world.process = nil
        }

        #expect(try run(rig, world) == nil)
        #expect(world.uptime < 30)
        #expect(world.opened.isEmpty)
        #expect(world.told.isEmpty)
        #expect(rig.installed == "1.0.0")
        #expect(rig.leftovers.isEmpty)
    }

    @Test func aGuardThatIsNotTheKeptCopyDoesNothing() throws {
        let rig = try Rig()
        let code = try rig.prepare().code
        try rig.install(version: "1.1.0")
        let world = World()
        world.owner = false
        world.own = code
        for place in [nil, rig.app, rig.root.appendingPathComponent("Previous")] as [URL?] {
            world.ownBundle = place
            #expect(throws: UpdateWayBack.Failure.changed) {
                try UpdateWayBackGuard(store: rig.store, platform: world.platform)
                    .run(expecting: code)
            }
        }
        #expect(world.opened.isEmpty && world.stopped.isEmpty)
        #expect(rig.installed == "1.1.0")
    }

    @Test func aFailedInstallBringsTheOldVersionBackUp() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.at(5) { world.owner = false }
        world.onOpen = { world.start(30, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.count == 1)
        #expect(rig.installed == "1.0.0")
        #expect(world.stopped.isEmpty)
    }

    @Test func aLongInstallIsNotMistakenForACrash() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.installing = true
        world.at(5) { world.owner = false }
        world.at(200) {
            try? rig.install(version: "1.1.0")
            world.installing = false
            world.start(20, open: true)
        }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.isEmpty)
    }

    @Test func nothingHappensWhileTheOldVersionIsStillSaving() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()

        #expect(try run(rig, world) == nil)
        #expect(world.opened.isEmpty && world.stopped.isEmpty)
        #expect(world.uptime >= UpdateWayBackWatch.ownerFor)
    }

    @Test func aStatusWithValuesThisVersionDoesNotKnowIsNotAFailure() throws {
        for (text, health) in [
            (
                #"{"pid":20,"writtenAt":"2027-01-15T08:00:00Z","state":"dreaming","screenRecording":"partly","databaseOpen":true}"#,
                UpdateWayBackWatch.Health.working
            ),
            (
                #"{"pid":20,"writtenAt":"2027-01-15T08:00:00Z","state":{"kind":"new"},"loginItem":7}"#,
                .starting
            ),
            ("a format from later", .starting),
            (#"{"pid":19,"writtenAt":"2027-01-15T08:00:00Z","databaseOpen":true}"#, .silent),
        ] {
            let rig = try Rig()
            let record = try rig.prepare()
            let world = World()
            world.owner = false
            world.process = 20
            world.status = UpdateReportedStatus.read(
                Data(text.utf8),
                changed: Date(timeIntervalSince1970: 1_800_000_000)
            )
            let guardian = UpdateWayBackGuard(store: rig.store, platform: world.platform)
            #expect(guardian.sight(record).health == health)
        }
    }

    @Test func aLaterVersionWithAnUnknownStatusIsNeverStopped() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.status = UpdateReportedStatus.read(
                Data("a format from later".utf8),
                changed: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty && world.told.isEmpty)
    }

    @Test(arguments: [true, false])
    func goingBackNeverEndsAPauseThatIsNotSaved(stillRunning: Bool) throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: false, state: .error, unsaved: true)
        }
        if !stillRunning { world.at(30) { world.process = nil } }

        let result = try run(rig, world)

        #expect(result?.outcome == .choiceNotSaved)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty)
        #expect(world.told == [result?.line])
        #expect(result?.line.contains("nothing is being recorded") == true)
    }

    @Test func aClockThatMovesBackNeverHidesAPauseThatIsNotSaved() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: false, state: .error, unsaved: true, after: -3_600)
        }

        #expect(try run(rig, world)?.outcome == .choiceNotSaved)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty)
    }

    @Test func aClockThatMovesBackNeverMakesAWorkingVersionLookFrozen() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: true, after: -3_600)
        }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty && world.told.isEmpty)
    }

    @Test func theOldAppIsKnownByWhenItStartedEvenIfTheClockMovedBack() throws {
        let rig = try Rig()
        let record = try rig.prepare(owner: getpid())
        let start = try #require(record.ownerStart)
        let alive = UpdateWayBackGuard.Platform.live(dataDirectory: rig.data).alive
        #expect(alive(getpid(), start))
        #expect(!alive(getpid(), start.addingTimeInterval(-1)))
        #expect(!alive(getpid(), start.addingTimeInterval(1)))
        #expect(alive(getpid(), nil))
        #expect(!alive(Int32.max, nil))
    }

    @Test func aVersionWithAnOpenLibraryAndAFailingRecorderIsNotReplaced() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: true, state: .error) }

        #expect(try run(rig, world) == nil)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty && world.told.isEmpty)
    }

    @Test func theOldCopysLastStatusIsNeverTakenForTheNewOne() throws {
        let rig = try Rig()
        let record = try rig.prepare(owner: 20)
        let world = World()
        world.owner = false
        world.process = 20
        let guardian = UpdateWayBackGuard(store: rig.store, platform: world.platform)
        world.report(20, open: true, after: -60)
        #expect(guardian.sight(record).health == .silent)
        world.report(20, open: true, after: 5)
        #expect(guardian.sight(record).health == .working)
        world.process = 21
        #expect(guardian.sight(record).health == .silent)
    }

    @Test(arguments: [true, false])
    func aVersionThatStoppedIsOpenedAgainUnlessAPauseIsNotSaved(unsaved: Bool) throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: true, unsaved: unsaved)
        }
        world.at(15) { world.process = nil }
        world.onOpen = { world.start(21, open: true) }

        let result = try run(rig, world)

        #expect(rig.installed == "1.1.0")
        #expect(world.opened.count == (unsaved ? 0 : 1))
        #expect(result?.outcome == (unsaved ? .choiceNotSaved : nil))
        #expect(world.told.count == (unsaved ? 1 : 0))
        #expect(world.told.allSatisfy { $0.contains("pause it again") })
    }

    @Test func aPauseThatCouldNotEvenBeReportedKeepsRecallClosed() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) { world.start(20, open: true) }
        world.at(12) { world.unsavedPause = true }
        world.at(15) { world.process = nil }

        #expect(try run(rig, world)?.outcome == .choiceNotSaved)
        #expect(world.opened.isEmpty)
        #expect(rig.installed == "1.1.0")
    }

    @Test func aFailedInstallWithAnUnsavedPauseSaysOnlyWhatIsTrue() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.at(5) { world.owner = false }
        world.onOpen = {
            world.process = 21
            world.report(21, open: true)
            world.at(world.uptime + 5) { world.unsavedPause = true }
            world.at(world.uptime + 8) { world.process = nil }
        }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.count == 1)
        #expect(world.told == [UpdateWayBackGuard.staysClosed])
        #expect(rig.store.result() == nil)
        #expect(rig.leftovers.isEmpty)
    }

    @Test func aMissingAppWithAnUnsavedPauseKeepsTheOnlyGoodCopy() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.unsavedPause = true
        world.at(5) {
            world.owner = false
            try? FileManager.default.removeItem(at: rig.app)
        }

        #expect(try run(rig, world)?.outcome == .couldNotGoBack)
        #expect(world.opened.isEmpty)
        #expect(world.told.count == 1 && world.told[0].contains("Download Recall again"))
        #expect(FileManager.default.fileExists(atPath: rig.store.copy.path))
        #expect(rig.store.result() == nil)
    }

    @Test func theSignalKeepsItsNameForLaterVersions() throws {
        #expect(
            UnsavedPauseSignal.name(for: URL(filePath: "/no-such-folder/Recall"))
                == "user.uid.\(getuid()).io.github.harsha0912.recall.unsaved-pause.037d00f2a0ead152a0a75f99ddbf1df311b4e2f10dbe78f4d2832695a3fc6eec"
        )
        let rig = try Rig()
        let link = rig.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.data)
        #expect(UnsavedPauseSignal.name(for: link) == UnsavedPauseSignal.name(for: rig.data))
        let later = rig.root.appendingPathComponent("later")
        let before = UnsavedPauseSignal.name(for: later)
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: false)
        #expect(UnsavedPauseSignal.name(for: later) == before)
    }

    @Test func theLastStopWithAnUnsavedPauseSaysSo() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.at(5) { world.owner = false }
        world.onOpen = {
            let last = world.opened.count == 2
            world.process = Int32(20 + world.opened.count)
            world.report(world.process ?? 0, open: true)
            world.at(world.uptime + 5) {
                world.unsavedPause = last
                world.process = nil
            }
        }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.count == 2)
        #expect(world.told == [UpdateWayBackGuard.staysClosed])
    }

    @Test func aRestoredAppThatIsReplacedByABrokenOneIsNotLeftInSilence() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        world.onOpen = {
            guard rig.installed == "1.0.0" else { return }
            try? rig.install(version: "1.2.0")
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(world.told == [UpdateWayBackGuard.notRecording])
    }

    @Test func theUnsavedPauseSignalNeedsNoFolderAndOutlivesTheApp() {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let guardian = UnsavedPauseSignal(dataDirectory: folder)
        #expect(!guardian.isOn)
        do {
            let app = UnsavedPauseSignal(dataDirectory: folder)
            app.isOn = true
        }
        #expect(guardian.isOn)
        let other = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        #expect(!UnsavedPauseSignal(dataDirectory: other).isOn)
        UnsavedPauseSignal(dataDirectory: folder).isOn = false
        #expect(!guardian.isOn)
    }

    @Test func aPauseThatWasSavedInTimeNoLongerKeepsRecallClosed() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: true, unsaved: true)
        }
        world.at(10) { world.report(20, open: true) }
        world.at(15) { world.process = nil }
        world.onOpen = { world.start(21, open: true) }

        #expect(try run(rig, world) == nil)
        #expect(world.opened.count == 1 && world.told.isEmpty)
    }

    @Test func aRestoredVersionThatStopsWithAnUnsavedPauseStaysClosed() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        world.onOpen = {
            guard rig.installed == "1.0.0" else { return }
            world.process = 30
            world.report(30, open: true, unsaved: true)
            world.at(world.uptime + 5) { world.process = nil }
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(rig.installed == "1.0.0")
        #expect(world.opened.count == 2)
        #expect(world.told == [UpdateWayBackGuard.staysClosed])
    }

    @Test(
        arguments: [
            nil, "{}", #"{"callMode":true}"#, #"{"paused":null,"visualRecordEnabled":null}"#,
            #"{"visualRecordEnabled":true}"#, #"{"paused":false}"#,
        ] as [String?]
    )
    func goingBackNeverTurnsOnASwitchThatHasNoAnswer(saved: String?) throws {
        let rig = try Rig()
        let file = rig.data.appendingPathComponent("control.json")
        try Data(#"{"paused":false,"visualRecordEnabled":true}"#.utf8).write(to: file)
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        world.at(6) {
            try? FileManager.default.removeItem(at: file)
            if let saved { try? Data(saved.utf8).write(to: file) }
        }
        world.onOpen = { if rig.installed == "1.0.0" { world.start(30, open: true) } }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(rig.installed == "1.0.0")
        let state = try RecordingControl(dataDirectory: rig.data).read()
        #expect(!state.recordsScreenPixels)
        #expect(state.paused == (saved?.contains(#""paused":false"#) != true))
        #expect((try? Data(contentsOf: file)) == saved.map { Data($0.utf8) })
    }

    @Test func nothingIsStoppedWhenTheDataFolderCannotBeWritten() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: false, state: .error)
            chmod(rig.data.path, 0o500)
        }
        defer { chmod(rig.data.path, 0o700) }

        #expect(try run(rig, world)?.outcome == .choiceNotSaved)
        #expect(rig.installed == "1.1.0")
        #expect(world.stopped.isEmpty)
        #expect(rig.store.result()?.outcome == .choiceNotSaved)
    }

    @Test func aPauseMadeWhileGoingBackStopsTheSwap() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world) {
            world.process = 20
            world.report(20, open: false, state: .error)
        }
        var platform = world.platform
        let stop = platform.stop
        platform.stop = { pid, app in
            world.report(20, open: false, state: .error, unsaved: true)
            return stop(pid, app)
        }
        let code = try rig.store.record().code
        world.own = code
        world.ownBundle = rig.store.copy
        let result = try UpdateWayBackGuard(store: rig.store, platform: platform)
            .run(expecting: code)

        #expect(result?.outcome == .choiceNotSaved)
        #expect(rig.installed == "1.1.0")
    }

    @Test func anInstallerThatNeverEndsIsReportedInsteadOfTriedForever() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        world.installing = true
        update(rig, world, start: nil)

        let result = try run(rig, world)

        #expect(result?.outcome == .couldNotGoBack)
        #expect(rig.installed == "1.1.0")
        #expect(world.told == [result?.line])
        #expect(rig.store.result() == result)
        #expect(rig.clones.withLock { $0 } == 3)
        #expect(world.uptime < 2_000)
    }

    @Test func theFailedVersionIsRememberedEvenIfItForgetsTheResult() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        let platform = world.platform
        var checked = platform
        checked.running = { app in
            if rig.clones.withLock({ $0 }) == 2, rig.installed == "1.1.0" {
                rig.store.forgetResult()
            }
            return platform.running(app)
        }
        world.own = record.code
        world.ownBundle = rig.store.copy
        let result = try UpdateWayBackGuard(store: rig.store, platform: checked)
            .run(expecting: record.code)

        #expect(result?.outcome == .wentBack)
        #expect(rig.store.result() == result)
    }

    @Test func aNewUpdateKeepsItsCopyWhenTheFirstWatchEnds() throws {
        let rig = try Rig()
        _ = try rig.prepare()
        let world = World()
        update(rig, world, start: nil)
        world.onOpen = {
            guard rig.installed == "1.0.0" else { return }
            world.start(30, open: true)
            world.at(world.uptime + 5) { _ = try? rig.prepare(owner: 30) }
        }

        #expect(try run(rig, world)?.outcome == .wentBack)
        #expect(try rig.store.record().owner == 30)
        #expect(rig.leftovers.contains("Previous"))
    }

    @Test func aCopyStillBeingMadeIsNotDeleted() throws {
        let rig = try Rig()
        _ = try rig.prepare(owner: 10)
        let world = World()
        let half = rig.store.folder.appendingPathComponent(".copy-half")
        update(rig, world) { world.start(20, open: true) }
        world.at(12) {
            rig.store.dismiss(pid: 20)
            try? FileManager.default.createDirectory(
                at: half,
                withIntermediateDirectories: false
            )
        }

        #expect(try run(rig, world) == nil)
        #expect(FileManager.default.fileExists(atPath: half.path))
    }

    @Test func aStatusFromAnotherLaunchIsNotTrusted() throws {
        let rig = try Rig()
        let record = try rig.prepare()
        let world = World()
        world.owner = false
        world.report(19, open: true)
        world.process = 20
        let guardian = UpdateWayBackGuard(store: rig.store, platform: world.platform)
        #expect(guardian.sight(record).health == .silent)
    }
}
