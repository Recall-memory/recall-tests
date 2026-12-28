import AppKit
import Foundation
import RecallCore
import ScreenCaptureKit

struct CaptureSurvey: Sendable {
    var exclusions: ExclusionList
    var unreadAddress: UnreadAddressPolicy = .leaveOut
    var recordingEvidence = false
    var detection: BrowserDetection = .shared
    var addresses = BrowserWindowAddresses()
    var records = WindowRecords()
    var family = LeftOutFamily()
    var names = LeftOutNames()
    var programID: @Sendable (Int32) -> ProgramID = ProgramID.of
    var registeredID: @Sendable (Int32) -> String? = ProgramID.registered
    var folderID: @Sendable (String?) -> ProgramID = ProgramID.at
    var engineAnswer: @Sendable (String?, String) -> Bool? = {
        CaptureSurvey.engine(at: $0, bundleID: $1)
    }
    var geckoAnswer: (@Sendable (ScreenApp) -> Bool?)?
    var windowServer = WindowServerProcess()
    var leftOutPrograms = LeftOutPrograms()
    var stamp: AppPresence.Stamp = { ProgramStamp($0) }
    var isAlive: AppPresence.Life = ProcessOrigin.isAlive
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var presence: AppPresence?
    var ownProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    var processBundleID: String? = Bundle.main.bundleIdentifier

    var ownBundleID: String {
        guard let processBundleID, !processBundleID.isEmpty else {
            return AccessibilityReader.recallBundleID
        }
        return processBundleID
    }

    func take(
        phase: (String) -> Void = { _ in }
    ) async throws -> (SCShareableContent, CaptureFilterPlan) {
        phase("window list")
        let startedAt = ContinuousClock.now
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.everything()
        } catch {
            presence?.surveyFailed(at: startedAt)
            throw error
        }
        phase("reading windows")
        return (content, plan(of: content, listedAt: startedAt))
    }

    func plan(
        of content: SCShareableContent,
        listedAt time: ContinuousClock.Instant = .now
    ) -> CaptureFilterPlan {
        plan(
            apps: content.screenApps(detection: detection),
            windows: content.screenWindows(),
            listedAt: time
        )
    }

    func plan(
        apps listed: [ScreenApp],
        windows: [ScreenWindow],
        listedAt time: ContinuousClock.Instant
    ) -> CaptureFilterPlan {
        guard unreadAddress != .saveEveryWindow else {
            return everyWindowPlan(apps: listed, windows: windows)
        }
        let apps = identified(listed, windows: windows)
        let deadline = ContinuousClock.now + addresses.budget
        let titleReads = WindowTitleReads.recorded(
            windows: windows,
            processIDs: titledProcessIDs(apps: apps),
            records: records,
            deadline: min(deadline, ContinuousClock.now + WindowTitleReads.budget)
        )
        let reads = addresses.recordedReads(
            windows: windows,
            browserPIDs: Set(apps.filter(\.isBrowser).map(\.processID)),
            records: records,
            deadline: deadline
        )
        let plan = CaptureFilterPlan.make(
            apps: apps,
            windows: windows,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            browserReads: reads,
            titleReads: titleReads,
            unreadAddress: unreadAddress,
            recordingEvidence: recordingEvidence
        )
        presence?.surveyed(
            AppPresence.Survey(
                apps: apps,
                windows: windows,
                exceptedWindowIDs: plan.exceptedWindowIDs,
                browserReads: reads,
                titleReads: titleReads
            ),
            at: time
        )
        return plan
    }

    func newPresence() -> AppPresence {
        AppPresence(
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            trace: ProcessOrigin.bundleIDs(of:),
            stamp: stamp,
            isAlive: isAlive,
            parents: ProcessOrigin.parents(of:),
            programs: ProcessOrigin.running,
            leftOutPrograms: leftOutPrograms,
            refusesAll: unreadAddress == .saveEveryWindow
        )
    }

    func identified(_ apps: [ScreenApp], windows: [ScreenWindow]) -> [ScreenApp] {
        guard recordingEvidence else { return apps }
        let shown = Set(windows.lazy.filter(\.isOnScreen).map(\.processID))
        return windowServer.naming(apps, shown: shown, exclusions: exclusions)
    }

    func everyWindowPlan(
        apps: [ScreenApp],
        windows: [ScreenWindow],
        isGecko: ((ScreenApp) -> Bool?)? = nil
    ) -> CaptureFilterPlan {
        let since = names.time
        let listed = family.living(apps)
        let named = identified(listed)
        let apps = named.apps
        let isGecko = isGecko ?? { self.isGecko($0) }
        let answers = apps.map { (processID: $0.processID, isGecko: isGecko($0)) }
        let gecko = Set(answers.filter { $0.isGecko == true }.map(\.processID))
        let unsure = Set(answers.filter { $0.isGecko == nil }.map(\.processID))
            .union(named.unreadable)
        let list = exclusions.effectiveBundleIDs
        let bundles = list.map { $0.lowercased() }
        resolveTraces(list: bundles)
        var reasons: [Int32: Set<String>] = [:]
        let unseen = family.living(family.unseen(besides: apps))
        let hidden = Set(unseen.filter { isGecko($0) == true }.map(\.processID))
        for app in apps + unseen {
            let because = whyLeftOut(app, list: bundles, isGecko: gecko.union(hidden))
            if !because.isEmpty { reasons[app.processID] = because }
        }
        let known = CaptureFilterPlan.leftOut(
            apps: apps,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            also: gecko.union(reasons.keys)
        )
        let remembered = family.all(
            among: apps,
            from: reasons,
            unsure: Set(family.living(apps).map(\.processID)).intersection(unsure),
            following: list
        )
        rememberForPictures()
        leftOutPrograms.forgetEnded(at: now, isAlive: isAlive, stamp: stamp)
        let staysOut = remembered.union(known).union(names.learned(since: since))
        let appNames = Self.names(of: listed + apps + unseen)
        let stillApps = family.living(apps)
        let others = Set((stillApps + family.living(unseen)).map(\.processID))
            .subtracting(staysOut)
        names.surveyed(
            leftOut: appNames.filter { staysOut.contains($0.key) },
            living: others,
            started: family.started(appNames.keys),
            since: since
        )
        let visible = Set(
            windows.lazy.filter { $0.isOnScreen && !$0.frame.isEmpty }.map(\.processID)
        )
        names.saw(visible)
        let leftOutNames = names.leftOut(showing: visible)
        let sameName = Set(appNames.filter { !$0.value.isDisjoint(with: leftOutNames) }.keys)
        let missing = sameName.subtracting(staysOut).flatMap { appNames[$0] ?? [] }
        names.keepsOut(Set(missing).intersection(leftOutNames))
        var plan = CaptureFilterPlan.make(
            apps: stillApps,
            windows: windows,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID,
            unreadAddress: .saveEveryWindow,
            recordingEvidence: recordingEvidence,
            geckoProcessIDs: gecko.union(unsure),
            leftOutFamily: staysOut,
            sameName: sameName
        )
        plan.leftOutNames.bundleIDs = leftOutNames
        plan.appNames = appNames.filter { plan.includedProcessIDs.contains($0.key) }
        return plan
    }

    static let lookInterval: Duration = .milliseconds(500)

    func keepLooking(every interval: Duration = Self.lookInterval) -> Task<Void, Never>? {
        guard unreadAddress == .saveEveryWindow else { return nil }
        return Task.detached(priority: .userInitiated) {
            while (try? await Task.sleep(for: interval)) != nil { rememberStartedPrograms() }
        }
    }

    func rememberStartedPrograms() {
        guard unreadAddress == .saveEveryWindow else { return }
        let apps = family.living(family.unseen(besides: []))
        let list = exclusions.effectiveBundleIDs
        let bundles = list.map { $0.lowercased() }
        resolveTraces(list: bundles)
        let gecko = Set(apps.filter { isGecko($0) == true }.map(\.processID))
        var reasons: [Int32: Set<String>] = [:]
        for app in apps {
            let because = whyLeftOut(app, list: bundles, isGecko: gecko)
            if !because.isEmpty { reasons[app.processID] = because }
        }
        let members = family.all(among: apps, from: reasons, following: list)
        names.looked(
            leftOut: Self.names(of: apps).filter { members.contains($0.key) },
            started: family.started(members)
        )
        rememberForPictures()
    }

    private func rememberForPictures() {
        leftOutPrograms.add(
            family.reasons.reduce(into: [Int32: LeftOutPrograms.Found]()) { found, member in
                guard !member.value.bundleIDs.isEmpty else { return }
                let program = stamp(member.key)
                if let program, let started = member.value.started, program.started != started {
                    return
                }
                found[member.key] = LeftOutPrograms.Found(
                    program: program,
                    bundleIDs: member.value.bundleIDs
                )
            }
        )
    }

    private func resolveTraces(list: [String]) {
        let traces = names.unresolved
        guard !traces.isEmpty else { return }
        var engines: [ProgramTrace.Step: Bool?] = [:]
        func app(_ step: ProgramTrace.Step) -> ScreenApp? {
            guard case .known(let bundleID) = folderID(step.path) else { return nil }
            return ScreenApp(processID: step.processID, bundleID: bundleID, kind: .other)
        }
        func reasons(_ trace: ProgramTrace) -> Set<String> {
            trace.steps.reduce(into: []) { found, step in
                guard let app = app(step) else { return }
                let engine = Self.isGecko(
                    app,
                    engine: engineAnswer(step.path, app.bundleID),
                    detection: detection
                )
                engines[step] = .some(engine)
                let gecko: Set<Int32> = engine == true ? [app.processID] : []
                found.formUnion(whyLeftOut(app, list: list, isGecko: gecko))
            }
        }
        let sure = family.learn(
            traces,
            because: reasons,
            following: exclusions.effectiveBundleIDs
        )
        var leftOut: [Int32: Set<String>] = [:]
        var maybe: [Int32: Set<String>] = [:]
        for trace in traces {
            guard let own = trace.steps.first else { continue }
            let processID = own.processID
            let ownID = programID(processID)
            let found = [ownID, folderID(own.path)]
            let known: Set<String> = found.reduce(into: []) {
                if case .known(let bundleID) = $1 { $0.insert(bundleID.lowercased()) }
            }
            if sure.contains(trace) {
                leftOut[processID, default: []].formUnion(known)
                if known.isEmpty || !ownID.isKnown && isRunning(own) {
                    leftOut[processID, default: []].insert("")
                }
                let isUnnamed = known.isEmpty && found.contains(.unreadable)
                maybe[processID, default: []].insert(isUnnamed ? LeftOutNames.anyName : "")
            } else if known.isEmpty, found.contains(.unreadable) {
                maybe[processID, default: []].insert("")
            } else if let engine = engines[own], engine == nil {
                maybe[processID, default: []].formUnion(known.union([""]))
            }
        }
        names.resolved(traces, leftOut: leftOut, maybe: maybe)
    }

    private func isRunning(_ program: ProgramTrace.Step) -> Bool {
        let app = ScreenApp(processID: program.processID, bundleID: "", kind: .other)
        return !family.living([app]).isEmpty
            && family.started([program.processID])[program.processID] == program.started
    }

    private static func engine(at path: String?, bundleID: String) -> Bool? {
        guard let path else { return nil }
        return GeckoBrowser.answer(
            for: 0,
            bundleID: bundleID,
            bundle: nil,
            processes: GeckoProcesses(),
            started: { _ in nil },
            executable: { _ in URL(filePath: path) }
        )
    }

    private static func names(of apps: [ScreenApp]) -> [Int32: Set<String>] {
        apps.reduce(into: [:]) {
            let isBlank = ProgramID.isBlank($1.bundleID)
            $0[$1.processID, default: []].insert(isBlank ? "" : $1.bundleID.lowercased())
        }
    }

    private func identified(_ apps: [ScreenApp]) -> (apps: [ScreenApp], unreadable: Set<Int32>) {
        var unreadable: Set<Int32> = []
        let started = family.started(
            apps.lazy.filter { ProgramID.isBlank($0.bundleID) }.map(\.processID)
        )
        let named = apps.map { app in
            guard ProgramID.isBlank(app.bundleID) else { return app }
            var app = app
            let answer = names.programID(
                of: app.processID,
                started: started[app.processID],
                registered: registeredID,
                look: programID
            )
            switch answer {
            case .known(let bundleID): app.bundleID = bundleID
            case .unreadable: unreadable.insert(app.processID)
            case .none: break
            }
            return app
        }
        return (named, unreadable)
    }

    private func whyLeftOut(
        _ app: ScreenApp,
        list: [String],
        isGecko: Set<Int32>
    ) -> Set<String> {
        let staysOut =
            app.processID == ownProcessID || isGecko.contains(app.processID)
            || GeckoBrowser.isListed(bundleID: app.bundleID)
            || LeftOutFamily.isSystemDialog(bundleID: app.bundleID)
            || CaptureFilterPlan.belongs(
                bundleID: app.bundleID,
                toAnyOf: [ownBundleID.lowercased()]
            )
        var because: Set<String> = staysOut ? [LeftOutFamily.always] : []
        if CaptureFilterPlan.belongs(bundleID: app.bundleID, toAnyOf: list) {
            because.insert(app.bundleID.lowercased())
        }
        return because
    }

    private func isGecko(_ app: ScreenApp) -> Bool? {
        if let geckoAnswer { return geckoAnswer(app) }
        return Self.isGecko(app, detection: detection)
    }

    static func mayBeGecko(_ app: ScreenApp, detection: BrowserDetection = .shared) -> Bool {
        isGecko(app, detection: detection) != false
    }

    static func isGecko(_ app: ScreenApp, detection: BrowserDetection = .shared) -> Bool? {
        if GeckoBrowser.isListed(bundleID: app.bundleID) { return true }
        let answer = GeckoBrowser.answer(
            for: app.processID,
            bundleID: app.bundleID,
            bundle: NSRunningApplication(processIdentifier: app.processID)?.bundleURL
        )
        return isGecko(app, engine: answer, detection: detection)
    }

    static func isGecko(
        _ app: ScreenApp,
        engine answer: Bool?,
        detection: BrowserDetection = .shared
    ) -> Bool? {
        if !app.isBrowser, detection.isNeverBrowser(bundleID: app.bundleID) { return false }
        return answer ?? (GeckoBrowser.mayBeGecko(bundleID: app.bundleID) ? nil : false)
    }

    func titledProcessIDs(apps: [ScreenApp]) -> Set<Int32> {
        guard !exclusions.recordsPrivateWindows else { return [] }
        let leftOut = CaptureFilterPlan.leftOut(
            apps: apps,
            exclusions: exclusions,
            ownProcessID: ownProcessID,
            ownBundleID: ownBundleID
        )
        return Set(
            apps.filter { !$0.isBrowser && !leftOut.contains($0.processID) }.map(\.processID)
        )
    }
}
