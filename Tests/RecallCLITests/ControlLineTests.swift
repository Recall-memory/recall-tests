import Foundation
import RecallCore
import RecallKit
import RecallProcessTestSupport
import Testing

@testable import RecallCLI

private let accessibility = "screen text (needs Accessibility)"

private struct Folder {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-control-line-\(UUID().uuidString)")

    init(savedSwitches: Bool = true) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if savedSwitches { try RecordingControl(dataDirectory: url).write(RecordingState()) }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    func write(
        _ state: AppStatus.State,
        accessibility: Bool = true,
        screen: PermissionState? = .granted,
        microphone: PermissionState? = .granted,
        message: String? = nil,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        at date: Date = Date()
    ) throws {
        try AppStatusFile.write(
            AppStatus(
                pid: pid,
                version: "0.1.0",
                accessibilityTrusted: accessibility,
                state: state,
                message: message,
                writtenAt: date,
                screenRecording: screen,
                microphone: microphone
            ),
            in: url
        )
    }

    func recall(_ arguments: String...) async throws -> [String] {
        try await recall(arguments)
    }

    func recall(_ arguments: [String]) async throws -> [String] {
        let result = try await runProcess(
            Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
                .appendingPathComponent("recall"),
            arguments + ["--data-dir", url.path],
            environment: ["HOME": url.path, "PATH": "/usr/bin:/bin"]
        )
        #expect(result.status == 0)
        return result.output.components(separatedBy: "\n")
    }

    func switches() async throws -> String {
        let lines = try await recall("status")
        let start = try #require(lines.firstIndex { $0.hasPrefix("Switches:") })
        return lines[start...(start + 1)].joined(separator: "\n")
    }
}

private final class Marker {}

private func deadPID() async throws -> Int32 {
    let process = try TestProcess(URL(fileURLWithPath: "/usr/bin/true"))
    _ = try await process.finish()
    return process.id
}

@Test func resumeDoesNotSayRecordingWhenRecallNeverRan() async throws {
    let folder = try Folder(savedSwitches: false)
    defer { folder.remove() }
    let lines = try await folder.recall("resume")
    #expect(lines.first == "not paused, call mode off, visual record off")
    #expect(lines[1].contains("has not run") && lines[1].contains("Open Recall"))
    let switches = try await folder.switches()
    #expect(switches.hasPrefix("Switches:      not paused,"))
    #expect(switches.contains("\n  Recall.app has not run"))
}

@Test func resumeDoesNotSayRecordingAfterRecallQuit() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try await folder.write(.recording, pid: deadPID())
    let lines = try await folder.recall("resume")
    #expect(lines.first == "not paused, call mode off, visual record on")
    #expect(lines[1] == "Recall.app is not running, so it is not recording. Open Recall to start.")
    #expect(try await folder.switches().contains("\n  Recall.app is not running"))
}

@Test(arguments: [AppStatus.State.needsPermission, .paused])
func resumeNamesAMissingAccessibilityPermission(state: AppStatus.State) async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(state, accessibility: false)
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.hasPrefix("not paused,"))
    #expect(text.contains("Not being saved: \(accessibility)."))
    #expect(text.contains("Run `recall permissions`"))
    #expect(!text.contains("microphone"))
}

@Test func statusNamesAMissingAccessibilityPermissionByTheSwitches() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.needsPermission, accessibility: false)
    let switches = try await folder.switches()
    #expect(switches.hasPrefix("Switches:      not paused,"))
    #expect(switches.contains(accessibility))
}

@Test func resumeSaysRecordingOnlyWhenRecallReportsIt() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.recording)
    #expect(
        try await folder.recall("resume") == ["recording, call mode off, visual record on", ""]
    )
}

@Test func aRecallThatWentQuietIsNotCalledRecording() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.recording, message: "Made up quiet notice")
    let switches = try await folder.switches()
    #expect(switches.hasPrefix("Switches:      not paused,"))
    #expect(switches.contains("may be missing some of what it should record"))
    #expect(!switches.contains("Made up"), "the line above already says it")
    #expect(try await folder.recall("pause") == ["paused, call mode off, visual record on", ""])
    let after = try await folder.switches()
    #expect(!after.contains("may be missing"))
}

@Test func recordingStillNamesWhatOtherMissingPermissionsLeaveOut() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.recording, screen: .denied, microphone: .notAsked)
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.hasPrefix("recording,"))
    #expect(text.contains("screen video (needs Screen Recording), microphone (needs Microphone)."))
}

@Test func screenVideoTurnedOffIsNotReportedAsBlocked() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.recording, screen: .denied)
    try Data(#"{"visualRecord":{"enabled":false}}"#.utf8)
        .write(to: folder.url.appendingPathComponent("config.json"))
    #expect(!(try await folder.recall("resume").joined().contains("screen video")))
}

@Test func aQuietRunningRecallIsNotCalledRecordingOrStopped() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.recording, at: Date().addingTimeInterval(-3_600))
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.hasPrefix("not paused,"))
    #expect(text.contains("may not be recording"))
    #expect(text.contains("If it says Pause Not Saved, do not quit Recall"))
}

@Test func aProblemStaysVisibleAfterRecallGoesQuiet() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(.error, at: Date().addingTimeInterval(-3_600))
    let lines = try await folder.recall("status")
    let start = try #require(lines.firstIndex { $0.hasPrefix("Switches:") })
    #expect(lines[start + 1].contains("last reported a problem"))
    #expect(lines[start + 1].contains("before you quit or reopen Recall"))
    #expect(lines.contains { $0.hasPrefix("Recall app:    not reporting (last seen") })
}

@Test func aProblemBeforeRecallStoppedIsNotAnsweredWithJustOpenRecall() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try await folder.write(.error, pid: deadPID())
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.contains("is not running"))
    #expect(text.contains("Check that the data folder is complete, then open Recall."))
}

@Test(
    arguments: [
        (.needsPermission, .granted, true), (.needsPermission, .denied, false),
        (.paused, .granted, false), (.starting, .granted, false), (.error, .granted, true),
    ] as [(AppStatus.State, PermissionState, Bool)]
)
func otherRecordingIsMentionedOnlyWhenSomethingCanStillRecord(
    state: AppStatus.State,
    others: PermissionState,
    expected: Bool
) async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(state, accessibility: false, screen: others, microphone: others)
    let text = try await folder.recall("resume").joined()
    #expect(text.contains("Not being saved: \(accessibility)"))
    #expect(text.contains("Other recording may continue.") == expected)
}

@Test(
    arguments: [
        (.paused, nil, "before you quit Recall"), (.starting, nil, "is starting to record"),
        (.paused, "screen locked", "is waiting (screen locked)"),
        (.error, "disk full", "reported a problem"),
    ] as [(AppStatus.State, String?, String)]
)
func resumeSaysWhatARunningRecallIsWaitingFor(
    state: AppStatus.State,
    message: String?,
    expected: String
) async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try folder.write(state, message: message)
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.hasPrefix("not paused,"))
    #expect(text.contains(expected))
}

@Test func anUnreadableAppStatusIsNotCalledRecording() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    try Data("{".utf8).write(to: AppStatusFile.url(in: folder.url))
    let text = try await folder.recall("resume").joined(separator: "\n")
    #expect(text.hasPrefix("not paused,"))
    #expect(text.contains("Cannot tell"))
}

@Test func withoutSavedSwitchesStatusSaysPausedUntilSomeoneResumes() async throws {
    let folder = try Folder(savedSwitches: false)
    defer { folder.remove() }
    try folder.write(.paused)
    let before = try await folder.switches()
    #expect(before.hasPrefix("Switches:      paused, call mode off, visual record off"))
    #expect(try await folder.recall("resume").first?.hasPrefix("not paused,") == true)
    #expect(try await folder.switches().hasPrefix("Switches:      not paused,"))
}

@Test(arguments: [["pause"], ["call-mode", "on"], ["call-mode", "off"]])
func onlyResumeStartsRecordingWithoutSavedSwitches(command: [String]) async throws {
    let folder = try Folder(savedSwitches: false)
    defer { folder.remove() }
    try folder.write(.paused)
    let first = try #require(try await folder.recall(command).first)
    #expect(first.hasPrefix("paused,") && first.hasSuffix("visual record off"))
    #expect(try await folder.switches().hasPrefix("Switches:      paused,"))
    #expect(try RecordingControl(dataDirectory: folder.url).read().paused)
}

@Test func aLostScreenVideoChoiceIsNamedUntilSomeoneChooses() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    let file = RecordingControl(dataDirectory: folder.url).fileURL
    try folder.write(.recording)
    let line = "Screen video is off because no choice is saved for it."
    for saved in [#"{"paused": true}"#, #"{"paused": false}"#] {
        try Data(saved.utf8).write(to: file)
        #expect(try await folder.switches().contains(line))
    }
    #expect(try await folder.recall("resume").contains { $0.hasPrefix(line) })
    let config = folder.url.appendingPathComponent("config.json")
    try Data(#"{"visualRecord": {"enabled": false}}"#.utf8).write(to: config)
    #expect(try await !folder.recall("status").joined().contains(line))
    try Data("{}".utf8).write(to: config)
    #expect(try await folder.recall("status").joined().contains(line))
    try RecordingControl(dataDirectory: folder.url).update { $0.visualRecordEnabled = false }
    #expect(try await !folder.recall("status").joined().contains(line))
}

@Test func aFolderRecallNeverUsedHasNoLostScreenVideoChoice() async throws {
    let folder = try Folder(savedSwitches: false)
    defer { folder.remove() }
    #expect(try await !folder.recall("resume").joined().contains("no choice is saved"))
    #expect(try await !folder.recall("status").joined().contains("no choice is saved"))
}

@Test func pauseStaysOneLineWhateverRecallIsDoing() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    #expect(try await folder.recall("pause") == ["paused, call mode off, visual record on", ""])
}

@Test func aLostMicrophoneChoiceIsNamedUntilSomeoneChooses() async throws {
    let folder = try Folder()
    defer { folder.remove() }
    let control = RecordingControl(dataDirectory: folder.url)
    try folder.write(.recording)
    let line = "The microphone is off because no choice is saved for it."
    try Data(#"{"paused": false}"#.utf8).write(to: control.fileURL)
    #expect(try await folder.recall("status").joined().contains(line))
    try control.update { $0.visualRecordEnabled = true }
    let status = try await folder.switches()
    #expect(status.contains(line) && !status.contains("Screen video is off"))
    try control.update { $0.microphoneEnabled = false }
    let chosen = try await folder.switches()
    #expect(!chosen.contains(line) && chosen.contains("microphone off"))
}
