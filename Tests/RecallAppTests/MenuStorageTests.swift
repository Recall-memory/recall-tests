import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallApp
@testable import RecallScreen

private let low = "Visual record: stopped (\(VideoSpace.Hold.low.message))"
private let unknown = "Visual record: stopped (\(VideoSpace.Hold.unknown.message))"

private func recording(_ line: String) -> MenuState {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.lastTick = .recording
    state.lastScreenText = Date()
    state.sourceLines = [line + ", disk space gap from private detail"]
    return state
}

@Test(arguments: [low, unknown])
func videoStorageHoldExplainsThePauseAndWhereToLook(_ line: String) {
    var state = recording(line)
    let title = line == low ? "Video Paused • Low Disk Space" : "Video Paused • Disk Space Unknown"
    let action =
        line == low
        ? MenuButton(title: "Review Storage…", action: .settings(.storage))
        : MenuButton(title: "Review Status…", action: .settings(.diagnostics))
    let entries = MenuModel.entries(for: state)
    #expect(entries.first == .info(title))
    #expect(entries.contains(.button(action)))
    #expect(state.savedAges(at: Date()) == nil)
    let status = StatusIconModel(state: state)
    #expect(status.glyph == .recording)
    #expect(status.tooltip.contains("Screen video is paused"))
    #expect(status.tooltip.contains("Check Settings → \(line == low ? "Storage" : "Status")."))
    #expect(!status.tooltip.contains("private detail"))

    state.sourceLines = ["Visual record: recording, disk space gap from yesterday"]
    #expect(state.menuWarning == nil)
    #expect(state.menuStatus == "Recording")
    #expect(StatusIconModel(state: state).tooltip == "Recall is recording.")
}

@Test func anOldVideoSpaceProblemDoesNotOverrideUserChoicesOrRecovery() {
    var state = recording(low)
    state.control.paused = true
    #expect(state.videoStorageIssue == nil)
    state.control.paused = false
    state.control.visualRecordEnabled = false
    #expect(state.videoStorageIssue == nil)
    state.control.visualRecordEnabled = true
    state.isAsleep = true
    #expect(state.videoStorageIssue == nil)
    state.isAsleep = false
    state.isAway = true
    #expect(state.videoStorageIssue == nil)
    state.isAway = false
    state.sourceLines.append("Audio: mic needs Microphone permission")
    #expect(state.videoStorageIssue == nil)
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(state.menuStatus == "Recording Limited")
    state.sourceLines[0] = "Visual record: recording, disk space gap from yesterday"
    #expect(state.videoStorageIssue == nil)
    #expect(state.menuWarning?.action == .settings(.permissions))
    #expect(state.menuStatus == "Microphone Access Needed")
    state.backupRemovalPending = true
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(state.menuWarning?.title == "Deletion Incomplete…")
}

@Test(
    arguments: [low, unknown],
    [
        "Audio: mic recording, last save failed: synthetic, system off",
        "Audio: mic waiting to retry (synthetic), system off",
        "Audio: mic saving nothing (synthetic), system off",
        "Audio: not answering after 10 s",
        "Screen text: not answering after 10 s",
        "Transcription: 0 chunks transcribed, 1 failed, last: synthetic",
    ]
)
func aVideoSpaceProblemHidesNoOtherFailure(_ line: String, _ other: String) {
    var state = recording(line)
    state.sourceLines.append(other)
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.menuWarning?.title == "Review Status…")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(StatusIconModel(state: state).tooltip == "Recall recording is limited.")
    state.sourceLines.removeLast()
    #expect(state.menuStatus == state.videoStorageIssue?.title)
    #expect(state.menuStatus.hasPrefix("Video Paused • "))
}

@Test func aQuietStopComesBeforeAVideoSpaceProblem() {
    for part in [QuietStop.Part.answering, .looking, .pictures] {
        var state = recording(low)
        let quiet = QuietStop(part: part, since: Date())
        state.quietStop = quiet
        #expect(state.menuStatus == quiet.menuTitle)
        #expect(state.menuWarning?.title == "Review Status…")
        #expect(StatusIconModel(state: state).tooltip == quiet.message + ".")
    }
}

@Test(arguments: [low, unknown])
func aVideoSpaceProblemHidesNoVideoThatCouldNotBeRemoved(_ line: String) {
    var state = recording(line)
    state.sourceLines[0] += ", 1 discarded video could not be removed"
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.menuWarning?.title == "Review Status…")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(StatusIconModel(state: state).tooltip == "Recall recording is limited.")
}
