import Foundation
import OSLog
import RecallCore
import RecallKit
import Testing

@testable import RecallApp

private func stopped(_ part: QuietStop.Part) -> MenuState {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.lastTick = .recording
    state.sourceLines = ["Screen text: recording, 3 moments", "Audio: mic recording"]
    state.quietStop = QuietStop(part: part, since: Date(timeIntervalSince1970: 1_800_000_000))
    return state
}

@Test func theMenuIconAndStatusSayWhenRecallStoppedLooking() throws {
    let state = stopped(.looking)
    let message = try #require(state.quietStop?.message)
    #expect(state.menuStatus == "Not Reading the Screen")
    #expect(state.menuWarning?.title == "Review Status…")
    #expect(StatusIconModel(state: state).glyph == .error)
    #expect(StatusIconModel(state: state).tooltip == message + ".")
    #expect(state.appStatus.state == .recording)
    #expect(state.appStatus.message == message)
    #expect(SettingsSection.diagnostics.entries(for: state).contains(.info(message + ".")))
    #expect(stopped(.pictures).menuStatus == "Recording Limited")
    #expect(stopped(.answering).menuStatus == "Recording Limited")
}

@Test func nobodyIsToldToQuitWhileRecallDeletesOrCleansUp() {
    var state = stopped(.looking)
    state.control.visualRecordEnabled = true
    state.sourceLines.append("Visual record: not answering")
    func says(_ line: String) -> Bool {
        SettingsSection.diagnostics.entries(for: state).contains(.info(line))
    }
    func advises(toWait: Bool) {
        #expect(says("If this stays, quit Recall and open it again.") == !toWait)
        #expect(
            says(
                "Recall is deleting or cleaning up, which can cause this. Wait until it’s done before you quit Recall."
            ) == toWait
        )
        #expect(state.videoNote.contains("If this stays, reopen Recall.") == !toWait)
        #expect(!state.videoNote.isEmpty)
    }

    advises(toWait: false)
    state.deletionsRunning = 1
    advises(toWait: true)
    state.deletionsRunning = 0
    state.isCleaningUp = true
    advises(toWait: true)
}

@Test func whileTheSettingsFileIsMissingTheAdviceIsToPutItBackFirst() {
    var state = stopped(.looking)
    state.control.visualRecordEnabled = true
    state.sourceLines.append("Visual record: not answering after 10 s")
    func lines() -> [String] {
        SettingsSection.diagnostics.entries(for: state).compactMap {
            if case .info(let text) = $0 { text } else { nil }
        }
    }
    func onlyReopens(_ line: String) -> Bool {
        line.contains("If this stays")
            || line.lowercased().contains("reopen recall")
                && !line.contains("Settings File Missing…")
    }
    #expect(lines().contains(where: onlyReopens))
    state.settingsWentMissing = true
    #expect(!lines().contains(where: onlyReopens))
    #expect(lines().contains(LostSettings.reopening))
    #expect(lines().count { $0.contains(LostSettings.reopening) } == 1)
    #expect(state.videoNote.contains(LostSettings.reopening))
    state.sourceLines[2] =
        "Visual record: stopped (the video encoder stopped answering too often, reopen Recall)"
    #expect(state.videoNote.contains(LostSettings.reopening))
    #expect(!state.videoNote.contains(where: onlyReopens))
    #expect(!lines().contains(where: onlyReopens))
    state.quietStop = nil
    #expect(lines().count { $0.contains(LostSettings.reopening) } == 1)
    state.control.callMode = true
    state.sourceLines[1] = "Audio: not answering after 10 s"
    #expect(state.soundRecorderIsStuck && !state.videoNote.isEmpty)
    #expect(lines().count { $0.contains(LostSettings.reopening) } == 1)
    state.sourceLines.removeLast()
    #expect(state.soundRecorderIsStuck && state.videoNote.isEmpty)
    #expect(lines().count { $0.contains(LostSettings.reopening) } == 1)
    state.isCleaningUp = true
    #expect(!lines().contains { $0.contains(LostSettings.reopening) })
    #expect(lines().contains(LostSettings.reopeningLater))
    #expect(!lines().contains(where: onlyReopens))
    state.quietStop = stopped(.looking).quietStop
    #expect(lines().contains { $0.hasSuffix("also choose “Settings File Missing…” in its menu.") })
    state.quietStop = nil
    state.sourceLines.append("Visual record: not answering after 10 s")
    #expect(state.videoNote.contains(LostSettings.reopeningLater))
}

@Test(arguments: [QuietStop.Part.looking, .answering, .pictures])
func theIconSaysTheQuietStopBeforeAnythingElseAboutRecording(part: QuietStop.Part) throws {
    var state = stopped(part)
    let message = try #require(state.quietStop?.message) + "."
    state.control = try JSONDecoder().decode(
        RecordingState.self,
        from: Data(#"{"paused":false}"#.utf8)
    )
    #expect(state.control.videoIsUnknown)
    state.sourceLines = [
        "Audio: mic needs Microphone permission", "Visual record: stopped (made up)",
    ]
    #expect(StatusIconModel(state: state).glyph == .error)
    #expect(StatusIconModel(state: state).tooltip == message)

    state.quietStop = nil
    let after = StatusIconModel(state: state)
    #expect(after.glyph == .needsPermission)
    #expect(after.tooltip.contains("Microphone Access Needed"))
    #expect(after.tooltip.contains("Screen video and the microphone are off"))

    state.sourceLines = ["Audio: mic waiting to retry (made up)"]
    #expect(StatusIconModel(state: state).tooltip.hasPrefix("Recall recording is limited."))
}

@Test func aQuietStopIsSaidBeforeAMissingMicrophone() {
    var state = stopped(.looking)
    state.sourceLines = ["Audio: mic needs Microphone permission"]
    #expect(state.menuStatus == "Not Reading the Screen")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    for part in [QuietStop.Part.answering, .pictures] {
        state.quietStop?.part = part
        #expect(state.menuStatus == "Recording Limited")
        #expect(state.menuWarning?.title == "Review Status…")
    }
    state.quietStop = nil
    #expect(state.menuStatus == "Microphone Access Needed")
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test func aQuietStopIsSaidBeforeMissingScreenAccessButNotBeforeAccessibility() {
    var state = stopped(.answering)
    state.sourceLines = ["Visual record: needs Screen Recording permission"]
    #expect(state.permissionProblem == "Screen Recording Access Needed")
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.menuWarning?.title == "Review Status…")
    state.lastTick = .needsPermission
    #expect(state.menuStatus == "Accessibility Access Needed")
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test func aStuckSoundRecorderAsksToWaitWhileRecallDeletesOrCleansUp() {
    let reopen = "If this stays, reopen Recall."
    let wait = "Recall is deleting or cleaning up. Reopen it only after that."
    var state = stopped(.answering)
    state.quietStop = nil
    state.control.callMode = true
    state.sourceLines[1] = "Audio: mic recording, system not answering"
    #expect(state.soundRecorderIsStuck)
    func advice() -> [String] {
        SettingsSection.diagnostics.entries(for: state).compactMap {
            guard case .info(let line) = $0, line == reopen || line == wait else { return nil }
            return line
        }
    }
    #expect(advice() == [reopen])
    state.deletionsRunning = 1
    #expect(advice() == [wait])
    state.deletionsRunning = 0
    state.isCleaningUp = true
    #expect(advice() == [wait])
    state.quietStop = QuietStop(part: .answering, since: Date())
    #expect(advice().isEmpty)
    state.quietStop = nil
    state.sourceLines.append("Visual record: not answering after 10 s")
    for (cleaning, line) in [(false, reopen), (true, wait)] {
        state.isCleaningUp = cleaning
        let shown = SettingsSection.diagnostics.entries(for: state).filter {
            if case .info(let text) = $0 { text.contains(line) } else { false }
        }
        #expect(shown.count == 1)
    }
    state.isCleaningUp = false
    state.sourceLines[2] =
        "Visual record: stopped (the video encoder stopped answering too often, reopen Recall)"
    #expect(state.videoNote.contains("Reopen Recall to fix it."))
    #expect(advice().isEmpty)
}

@Test func aQuietStopIsNeverShownWhilePausedLockedOrAsleep() {
    var paused = stopped(.looking)
    paused.control.paused = true
    var locked = stopped(.looking)
    locked.isAway = true
    var asleep = stopped(.looking)
    asleep.isAsleep = true
    for state in [paused, locked, asleep] {
        #expect(state.shownQuietStop == nil)
        #expect(state.expectedWork == QuietWatch.Expected())
        #expect(StatusIconModel(state: state).glyph != .error)
        #expect(state.appStatus.message?.contains("looked") != true)
    }
}

@Test func aPauseThatIsStillClosingIsNeverCalledAStop() {
    for (closing, pausing) in [(["Audio"], false), ([], true), (["Visual record"], true)] {
        var state = stopped(.looking)
        state.control.paused = true
        state.stillClosing = closing
        state.isPausing = pausing
        #expect(state.shownQuietStop == nil)
        #expect(state.expectedWork == QuietWatch.Expected())
        #expect(state.menuStatus != "Not Reading the Screen")
        #expect(state.appStatus.state == .paused)
        #expect(state.appStatus.message?.contains("looked") != true)
    }
}

@Test func screenTextThatIsBeingStartedAgainIsNotAlsoCalledAStop() {
    var state = stopped(.looking)
    state.lastTick = .failed("made up")
    state.sourceLines = ["Screen text: failed to start: made up, trying again in 8 s"]
    #expect(state.shownQuietStop == nil)
    #expect(state.expectedWork == QuietWatch.Expected())
    #expect(state.appStatus.message == "made up")
}

@Test(arguments: [
    ("failed to start: made up, trying again in 8 s", false),
    ("failed to start: made up, trying again when recording resumes", false),
    ("not answering after 10 s", false), ("starting", false),
    ("recording, 4 frames kept, 1 segments saved", true),
    ("no frames from macOS for 40 s, 4 frames kept, 1 segments saved", true),
    ("off (text only)", false),
    ("paused while away", false),
    ("stopped (needs Screen Recording permission)", false),
    ("stopped (made up: not enough free space), 4 frames kept", false),
    ("stopped (macOS stopped answering), trying again in 8 s", false),
])
func picturesAreExpectedOnlyWhileTheRecorderSaysItRecords(line: String, expected: Bool) {
    var state = stopped(.pictures)
    state.quietStop = nil
    #expect(state.expectedWork == QuietWatch.Expected(text: true, pictures: false))
    state.sourceLines.append("Visual record: \(line)")
    #expect(state.expectedWork == QuietWatch.Expected(text: true, pictures: expected))
    state.control.visualRecordEnabled = false
    #expect(state.expectedWork == QuietWatch.Expected(text: true, pictures: false))
    state.lastTick = .needsPermission
    #expect(state.expectedWork == QuietWatch.Expected())
}

@Test func aFirstLookThatNeverEndsIsShownInsteadOfStarting() {
    var state = stopped(.looking)
    state.lastTick = nil
    #expect(state.phase == .starting)
    #expect(state.expectedWork.text)
    #expect(state.menuStatus == "Not Reading the Screen")
    #expect(StatusIconModel(state: state).glyph == .error)
    #expect(state.statusPageLine == "Not Reading the Screen")
    state.quietStop?.part = .answering
    #expect(state.statusPageLine == "Recording Limited")
    state.quietStop = nil
    #expect(state.statusPageLine == "Starting…")
    state.isDatabaseOpen = false
    #expect(!state.expectedWork.text)
}

@MainActor
@Test func aStatusWithANoticeStaysFreshWhileNothingElseWritesIt() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-quiet-status-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = AppStatusWriter(
        dataDirectory: folder,
        logger: Logger(subsystem: "invalid.recall.tests", category: "quiet"),
        omitsMicrophone: false,
        readPermissions: {
            PermissionReport(
                accessibility: .granted,
                screenRecording: .granted,
                microphone: .granted
            )
        },
        readLoginItem: { .disabled }
    )
    let first = Date(timeIntervalSince1970: 1_800_000_000)
    let state = stopped(.looking)
    writer.write(state, now: first)
    writer.refreshStartupIfDue(state, now: first.addingTimeInterval(10))
    #expect(try AppStatusFile.read(in: folder)?.writtenAt == first)
    writer.refreshStartupIfDue(state, now: first.addingTimeInterval(40))
    let status = try #require(try AppStatusFile.read(in: folder))
    #expect(status.writtenAt == first.addingTimeInterval(40))
    #expect(status.message == state.quietStop?.message)
}
