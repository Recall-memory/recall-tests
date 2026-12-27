import Foundation
import RecallCore
import Testing

@testable import RecallApp

private func recording(_ lines: String..., callMode: Bool = false) -> MenuState {
    var state = MenuState()
    state.isDatabaseOpen = true
    state.lastTick = .recording
    state.control.callMode = callMode
    state.sourceLines = lines
    return state
}

private func words(_ entries: [MenuEntry]) -> [String] {
    entries.compactMap {
        if case .info(let text) = $0 { return text }
        return nil
    }
}

private func opensPermissions(_ entries: [MenuEntry]) -> Bool {
    entries.contains {
        if case .button(let button) = $0 { return button.action == .settings(.permissions) }
        return false
    }
}

@Test(arguments: [
    "waiting to retry (synthetic)", "not answering", "saving nothing (no system audio arrived)",
    "recording, last save failed: synthetic",
])
func theFirstLineNeverSaysAllIsWellWhileACallIsNotSaved(_ system: String) {
    var state = recording("Audio: mic recording, system \(system)", callMode: true)
    #expect(words(MenuModel.entries(for: state)) == ["Recording Limited"])
    state.backupRemovalPending = true
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.menuWarning?.title == "Deletion Incomplete…")
    state.backupRemovalPending = false
    state.sourceLines = ["Audio: mic recording, system off"]
    #expect(state.menuStatus == "Recording")
    state.sourceLines = ["Audio: mic recording, system \(system)"]
    state.control.callMode = false
    #expect(state.menuStatus == "Recording")
}

@Test(arguments: [
    "saving nothing (no system audio arrived)",
    "saving nothing (no system audio arrived; silenced: a private window in Safari)",
    "recording (silenced: a private window in Safari)", "needs Screen Recording permission",
])
func callNotesNeverClaimSoundThatIsNotSaved(_ system: String) {
    for app in [MeetingApp.zoom, .teams, .meet] {
        var state = recording("Audio: mic recording, system \(system), 0 clips saved")
        state.meeting = MeetingStatus(active: MeetingEndpoint(app: app, pid: 14), episode: UUID())
        let lost = app.displayName + " · Its sound isn’t being saved"
        #expect(words(MenuModel.entries(for: state)).contains(lost))
        state.meeting.microphoneOnly = true
        #expect(state.meetingCaption == app.displayName + " · Microphone notes")
        state.meeting.microphoneOnly = false
        for down in [
            "not answering after 10 s", "stop still running after 10 s", "failed to start",
        ] {
            state.sourceLines = ["Audio: " + down]
            #expect(state.meetingCaption == app.displayName + " · Waiting to record its sound")
        }
        state.sourceLines = ["Audio: mic recording, system recording, 0 clips saved"]
        #expect(state.meetingCaption == state.meeting.caption)
    }
}

@Test func aSkippedMicrophoneKeepsTheHelpForASilencedCall() {
    let silenced = "system recording (silenced: a Safari window that could not be read)"
    var state = recording(
        "Audio: mic needs Microphone permission, " + silenced,
        callMode: true
    )
    #expect(
        words(MenuModel.entries(for: state)) == [
            "Microphone Access Needed", "App sound isn’t recorded", "Quit Safari to record it",
        ]
    )
    state.sourceLines.append("Visual record: stopped (needs Screen Recording permission)")
    #expect(words(MenuModel.entries(for: state)) == ["Screen Access Needed"])
}

@Test(arguments: [
    ("Audio: mic recording, system off", ["Recording"]),
    ("Audio: mic not connected, system off", ["Recording • No Microphone"]),
    (
        "Visual record: stopped (low disk space, video resumes at 6 GB free)",
        ["Video Paused • Low Disk Space"]
    ),
    ("Audio: mic needs Microphone permission, system off", ["Microphone Access Needed"]),
])
func theStatusPageStartsLikeTheMenu(_ line: String, _ expected: [String]) {
    var state = recording(line)
    #expect(words(SettingsSection.diagnostics.entries(for: state)) == expected + [line])
    state.control.paused = true
    #expect(words(SettingsSection.diagnostics.entries(for: state)).first == "Paused")
}

@Test func aStuckRecorderIsNotBlamedOnPermissions() {
    let reopen = "If this stays, reopen Recall."
    for line in ["Audio: mic recording, system not answering", "Audio: not answering after 10 s"] {
        let entries = SettingsSection.diagnostics.entries(for: recording(line, callMode: true))
        #expect(!opensPermissions(entries))
        #expect(words(entries).contains(reopen))
    }
    let unsaved = "Audio: mic recording, system recording, last save failed: synthetic"
    let failed = SettingsSection.diagnostics.entries(for: recording(unsaved, callMode: true))
    #expect(!opensPermissions(failed))
    #expect(!words(failed).contains(reopen))
    for line in [
        "Audio: mic recording, system waiting to retry (synthetic)",
        "Audio: mic recording, system needs Screen Recording permission",
        "Audio: mic recording, system saving nothing (no system audio arrived)",
    ] {
        let entries = SettingsSection.diagnostics.entries(for: recording(line, callMode: true))
        #expect(opensPermissions(entries))
        #expect(!words(entries).contains(reopen))
    }
}

@Test func aDeclinedScreenNeverHidesThatSpeechIsNotWrittenDown() {
    var state = recording(
        "Visual record: stopped (needs Screen Recording permission)",
        "Audio: mic recording, system off",
        "Transcription: 0 chunks transcribed, 3 failed, last: synthetic, 3 clips pending"
    )
    #expect(state.menuStatus == "Recording Limited")
    #expect(state.menuWarning?.action == .settings(.diagnostics))
    #expect(opensPermissions(SettingsSection.diagnostics.entries(for: state)))
    for silent in ["mic needs Microphone permission", "mic not connected"] {
        state.sourceLines[1] = "Audio: \(silent), system off"
        #expect(state.menuStatus == "Screen Access Needed")
    }
    state.sourceLines[1] = "Audio: mic recording, system off"
    state.control.microphoneEnabled = false
    #expect(state.menuStatus == "Screen Access Needed")
    state.control.microphoneEnabled = true
    #expect(state.menuStatus == "Recording Limited")
    state.sourceLines[2] =
        "Transcription: 5 chunks transcribed, 1 failed in system audio, last: synthetic"
    state.control.callMode = true
    #expect(state.menuStatus == "Screen Access Needed")
    #expect(state.menuWarning?.action == .settings(.permissions))
}

@Test func theIconSaysInWordsWhatIsMissing() {
    let words = { (state: MenuState) in StatusIconModel(state: state).tooltip }
    let noMicrophone = recording("Audio: mic not connected, system off")
    #expect(words(noMicrophone) == "Recall is recording. No microphone is connected.")
    let skipped = recording(
        "Visual record: stopped (low disk space, video resumes at 6 GB free)",
        "Audio: mic needs Microphone permission, system off"
    )
    #expect(words(skipped) == "Microphone Access Needed. Recall recording is limited.")
}
