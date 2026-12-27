import CoreGraphics
import Foundation
import RecallCore
import Testing

@testable import RecallScreen

private let display = CGRect(x: 0, y: 0, width: 1_000, height: 700)

final class LeftOutStage: @unchecked Sendable {
    struct Program {
        var parent: Int32
        var started: UInt64
        var app: ScreenApp
        var isListed: Bool
        var showsWindow: Bool
    }

    let lock = NSLock()
    private let origin = ContinuousClock.now
    private var seconds = 0.0
    var programs: [Int32: Program] = [:]
    var paths: [Int32: ProgramID] = [:]
    private var folders: [String: ProgramID] = [:]
    var beforeLookup: (@Sendable () -> Void)?
    var unclear: Set<String> = []
    var stillListed: [ScreenApp] = []
    var registered: [Int32: String] = [:]
    private var filterUpdates = 0
    let names: LeftOutNames
    private(set) var flow: FrameFlow!
    private(set) var watch: CaptureSurvey!

    init(lingers: Duration = .zero) {
        let box = Box()
        names = LeftOutNames(lingers: lingers, now: { box.stage?.now ?? .now })
        flow = FrameFlow(
            maxFramesPerSecond: 1,
            displays: 1,
            exclusions: .defaults,
            ledger: FrameLedger(now: { box.stage?.now ?? .now }, write: { _ in }),
            listWindows: { box.stage?.windows ?? [] },
            now: { box.stage?.now ?? .now },
            longestHold: HeldFrames.longestHoldForEveryWindow,
            leftOut: LeftOutWatch(names: names) {
                box.stage?.trace(of: $0) ?? ProgramTrace(steps: [])
            }
        )
        box.stage = self
        var list = ExclusionList.defaults
        list.recordsPrivateWindows = false
        list.bundleIDs.formUnion(["com.example.Vault"])
        watch = CaptureSurvey(exclusions: list, unreadAddress: .saveEveryWindow)
        watch.recordingEvidence = true
        watch.ownProcessID = 9
        watch.names = names
        watch.family = family
        watch.geckoAnswer = { _ in false }
        watch.engineAnswer = { _, name in box.stage?.engine(of: name) }
        watch.registeredID = { box.stage?.registered(of: $0) }
        watch.programID = {
            box.stage?.lookup?()
            return box.stage?.path(of: $0) ?? .none
        }
        watch.folderID = {
            box.stage?.lookup?()
            return box.stage?.folder(at: $0) ?? .unreadable
        }
    }

    private final class Box: @unchecked Sendable { weak var stage: LeftOutStage? }

    private var family: LeftOutFamily { LeftOutFamily(processes: processes) }

    private var processes: LeftOutFamily.Processes {
        LeftOutFamily.Processes(
            isGone: { [weak self] id in self?.read { $0[id] == nil } ?? true },
            ancestors: { [weak self] id in
                self?.read { programs in
                    var chain: [Int32] = []
                    var current = id
                    while let parent = programs[current]?.parent, parent > 1 {
                        chain.append(parent)
                        current = parent
                    }
                    return chain
                } ?? []
            },
            started: { [weak self] id in self?.read { $0[id]?.started } },
            running: { [weak self] in self?.read { Array($0.keys) } ?? [] },
            apps: { [weak self] in
                self?.read {
                    $0.values.filter { $0.isListed && !$0.app.bundleID.isEmpty }.map(\.app)
                        + (self?.stillListed ?? [])
                } ?? []
            }
        )
    }

    private func read<Result>(_ work: ([Int32: Program]) -> Result) -> Result {
        lock.withLock { work(programs) }
    }

    private func path(of id: Int32) -> ProgramID {
        lock.withLock {
            guard let program = programs[id] else { return .unreadable }
            let name = program.app.bundleID
            return paths[id] ?? (ProgramID.isBlank(name) ? .none : .known(name))
        }
    }

    private func registered(of id: Int32) -> String? { lock.withLock { registered[id] } }

    private func engine(of name: String) -> Bool? {
        lock.withLock { unclear.contains(name) ? nil : false }
    }

    private func folder(at path: String?) -> ProgramID {
        lock.withLock { path.flatMap { folders[$0] } ?? .unreadable }
    }

    private func trace(of id: Int32) -> ProgramTrace {
        ProgramTrace.of(id, processes: processes) { id in
            let place = path(of: id)
            return lock.withLock {
                let path = "/made-up/\(folders.count)"
                folders[path] = place
                return path
            }
        }
    }

    var now: ContinuousClock.Instant { time(lock.withLock { seconds }) }

    func time(_ seconds: Double) -> ContinuousClock.Instant {
        origin + .milliseconds(Int((seconds * 1_000).rounded()))
    }

    func go(to seconds: Double) { lock.withLock { self.seconds = seconds } }

    var updates: Int { lock.withLock { filterUpdates } }

    func start(
        _ id: Int32,
        _ bundleID: String,
        from parent: Int32 = 1,
        listed: Bool = true,
        shows: Bool = true
    ) {
        lock.withLock {
            programs[id] = Program(
                parent: parent,
                started: UInt64(seconds * 1_000) + 1,
                app: ScreenApp(processID: id, bundleID: bundleID, name: bundleID, kind: .other),
                isListed: listed,
                showsWindow: shows
            )
        }
    }

    func show(_ id: Int32, _ shows: Bool) { lock.withLock { programs[id]?.showsWindow = shows } }

    private var windows: [OnScreenWindow] {
        read { programs in
            programs.filter(\.value.showsWindow).keys.sorted().map {
                OnScreenWindow(windowID: UInt32($0), processID: $0, title: "", frame: display)
            }
        }
    }

    func plan() -> CaptureFilterPlan {
        let apps = read {
            $0.values.filter(\.isListed).map { program in
                var app = program.app
                app.parentProcessID = program.parent
                return app
            }
        }
        return watch.everyWindowPlan(
            apps: apps.sorted { $0.processID < $1.processID },
            windows: windows.map {
                ScreenWindow(
                    windowID: $0.windowID,
                    processID: $0.processID,
                    title: "",
                    frame: display
                )
            },
            isGecko: { _ in false }
        )
    }

    func begin() async { await flow.started(plan: plan(), displays: [1]) }

    private var lookup: (@Sendable () -> Void)? { lock.withLock { beforeLookup } }

    func picture(at seconds: Double) {
        go(to: seconds)
        var frame = squareFrame(x: 10, at: seconds)
        frame.heldAt = now
        _ = flow.arrived(frame, onDisplayAt: display)
    }

    func survey(
        at seconds: Double,
        change: @escaping @Sendable () -> Bool = { true }
    ) async -> [Double] {
        go(to: seconds)
        let early = Released()
        let result = await flow.surveyed(
            startedAt: now,
            plan: plan(),
            displays: [1],
            early: { early.add($0) }
        ) { [self] _ in
            lock.withLock { filterUpdates += 1 }
            return change()
        }
        early.add(result.released)
        return early.times
    }

    var named: Set<Int32> { get async { await flow.plan?.streamProcessIDs ?? [] } }
}

private final class Released: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Double] = []

    func add(_ frames: [ScreenFrame]) {
        lock.withLock {
            found += frames.map { $0.capturedAt.timeIntervalSince(moment(0)).rounded() }
        }
    }
    var times: [Double] { lock.withLock { found } }
}

private let notes = "com.example.Notes"
private let vault = "com.example.Vault"
private let browser = "com.example.Browser"

@Test func aCopyWithoutAWindowChangesNothing() async {
    let stage = LeftOutStage()
    stage.start(11, notes)
    stage.start(30, browser)
    stage.start(16, vault, shows: false)
    await stage.begin()
    stage.start(31, browser, from: 16, shows: false)
    stage.picture(at: 1)
    #expect(await stage.survey(at: 2) == [1])
    #expect(await stage.named == [11, 30])
    #expect(stage.updates == 0)

    stage.show(31, true)
    stage.picture(at: 3)
    #expect(await stage.survey(at: 4).isEmpty)
    #expect(await stage.named == [11])

    stage.picture(at: 7)
    stage.show(31, false)
    #expect(await stage.survey(at: 8) == [7])
    #expect(await stage.named == [11, 30])
    #expect(stage.updates == 2)
}

@Test func aLeftOutAppThatWasNeverInTheFilterCostsNothing() async {
    let stage = LeftOutStage()
    stage.start(11, notes)
    stage.start(16, vault, shows: false)
    await stage.begin()
    for round in 0..<20 {
        let time = Double(round * 2 + 1)
        let id = Int32(100 + round)
        stage.go(to: time - 0.5)
        stage.start(id, "com.example.Tool\(round % 3)", from: 16)
        stage.picture(at: time)
        #expect(await stage.survey(at: time + 0.5) == [time])
        stage.show(id, false)
    }
    #expect(stage.updates == 0)
}

@Test func aProgramOutsideAnyAppFolderIsRecordedUnlessALeftOutAppStartedIt() async {
    let stage = LeftOutStage()
    stage.start(11, notes)
    stage.start(16, vault, shows: false)
    stage.start(40, "")
    stage.start(41, " ", from: 16, shows: false)
    #expect(stage.plan().includedProcessIDs == [11, 40])
    stage.show(41, true)
    #expect(stage.plan().includedProcessIDs == [11])
}

@Test func namesAreComparedWithoutRegardToCase() async {
    let stage = LeftOutStage()
    stage.start(11, notes)
    stage.start(16, vault, shows: false)
    stage.start(30, "com.example.BROWSER")
    stage.start(31, browser, from: 16)
    #expect(stage.plan().includedProcessIDs == [11])
}

@Test func aProgramFolderSaysWhichAppItBelongsTo() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    func make(_ app: String, _ info: [String: String]?) throws -> URL {
        let contents = root.appending(path: app).appending(path: "Contents")
        try files.createDirectory(at: contents, withIntermediateDirectories: true)
        if let info {
            let data = try PropertyListEncoder().encode(info)
            try data.write(to: contents.appending(path: "Info.plist"))
        }
        return contents.appending(path: "MacOS/Program")
    }
    let named = try make("Named.app", ["CFBundleIdentifier": vault])
    let inner = try make("Named.app/Contents/Inner.app", ["CFBundlePackageType": "APPL"])
    let unnamed = try make("Unnamed.app", ["CFBundlePackageType": "APPL"])
    let unread = try make("Unread.app", nil)
    #expect(ProgramID.inside(named) == .known(vault))
    #expect(ProgramID.inside(inner) == .known(vault))
    #expect(ProgramID.inside(unnamed) == .none)
    #expect(ProgramID.inside(unread) == .unreadable)
    #expect(ProgramID.inside(URL(filePath: "/usr/bin/true")) == .none)
    #expect(ProgramID.of(-1) == .unreadable)
}

@Test func aListedAppThatStartsLaterStaysOut() async {
    let stage = LeftOutStage()
    stage.start(11, notes)
    await stage.begin()
    stage.start(16, vault)
    stage.picture(at: 1)
    #expect(await stage.survey(at: 2) == [1])
    #expect(await stage.named == [11])
    #expect(stage.updates == 0)
}

@Test func withoutALeftOutAppTheRuleNeverChangesTheFilter() async {
    let stage = LeftOutStage(lingers: .seconds(60))
    stage.start(11, notes)
    stage.start(30, browser)
    stage.start(31, browser, from: 11, shows: false)
    stage.start(32, "", from: 11)
    stage.start(33, "")
    await stage.begin()
    for round in 0..<60 {
        let time = Double(round * 2)
        stage.show(31, round % 3 == 0)
        stage.picture(at: time + 1)
        #expect(await stage.survey(at: time + 2) == [time + 1])
        #expect(stage.plan().leftOutNames.bundleIDs.isEmpty)
    }
    #expect(stage.updates == 0)
    #expect(await stage.named == [11, 30, 31, 32, 33])
}

@Test func aLeftOutAppThatStartsChangesNothingForAppsWithoutAName() async {
    let stage = LeftOutStage(lingers: .seconds(60))
    stage.start(11, notes)
    stage.start(33, "")
    await stage.begin()
    stage.start(16, vault)
    stage.picture(at: 1)
    _ = await stage.survey(at: 2)
    stage.picture(at: 3)
    #expect(await stage.survey(at: 4) == [3])
    #expect(stage.updates == 0)
    #expect(await stage.named == [11, 33])
}

@Test func theOwnAppIsBackAWhileAfterTheLastWindow() async {
    let stage = LeftOutStage(lingers: .seconds(15))
    stage.start(11, notes)
    stage.start(30, browser)
    stage.start(16, vault, shows: false)
    stage.start(31, browser, from: 16)
    await stage.begin()
    stage.picture(at: 1)
    #expect(await stage.survey(at: 2) == [1])
    stage.picture(at: 3)
    stage.show(31, false)
    for time in [4.0, 10, 17] {
        _ = await stage.survey(at: time)
        #expect(await stage.named == [11])
    }
    #expect(stage.updates == 0)
    _ = await stage.survey(at: 19)
    #expect(await stage.named == [11, 30])
    #expect(stage.updates == 1)
}
