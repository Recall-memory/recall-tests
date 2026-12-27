import Foundation
import RecallAudio
import RecallCore
import RecallStorage
import RecallTestSupport
import Testing

@testable import RecallKit

private func folder(config: String? = nil) throws -> URL {
    let url = temporaryFolder()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    if let config { try Data(config.utf8).write(to: ConfigFile.url(in: url)) }
    return url
}

private func switchedOn(in directory: URL) throws -> RecordingControl {
    let control = RecordingControl(dataDirectory: directory)
    var state = RecordingState(callMode: true)
    state.visualTrial = VisualTrial(steadySampling: true, saveEveryWindow: true)
    try control.write(state)
    return control
}

private func recordsPrivate(_ directory: URL) throws -> Bool {
    try ConfigFile.load(dataDirectory: directory).exclusions.recordsPrivateWindows
}

private func lock(_ file: URL, _ on: Bool = true) throws {
    try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: file.path)
}

private func asANewProcess<Answer>(
    _ directory: URL,
    _ read: (URL) throws -> Answer
) throws -> Answer {
    let files = FileManager.default
    let copy = temporaryFolder()
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: copy) }
    for name in try files.contentsOfDirectory(atPath: directory.path) {
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        try data.write(to: copy.appendingPathComponent(name))
    }
    return try read(copy)
}

private actor SwitchFollower: CaptureSource {
    nonisolated let name = "Visual record"
    private(set) var savesEveryWindow: Bool?

    func start() async throws {}
    func stop() async {}
    func apply(_ state: RecordingState) async {
        savesEveryWindow = state.visualTrial.saveEveryWindow
    }
    func statusLine() async -> String { "fine" }
    func discardBuffered() async {}
}

@Suite struct RecordChoiceTests {
    @Test func aRunningRecorderFollowsTheChoiceWithoutARestart() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let control = try switchedOn(in: directory)
        try RecordChoiceFile.save(.everyWindow, in: directory)
        let recorder = SwitchFollower()
        let live = LiveSources(sources: [recorder])
        await live.start(control: control)
        #expect(await recorder.savesEveryWindow == true)

        try FileManager.default.removeItem(at: RecordChoiceFile.url(in: directory))
        while await recorder.savesEveryWindow != false {
            try await Task.sleep(for: .milliseconds(20))
        }

        try RecordChoiceFile.save(.everyWindow, in: directory)
        while await recorder.savesEveryWindow != true {
            try await Task.sleep(for: .milliseconds(20))
        }

        let file = RecordChoiceFile.url(in: directory)
        try lock(file)
        defer { try? lock(file, false) }
        #expect(throws: (any Error).self) {
            try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
        }
        while await recorder.savesEveryWindow != false {
            try await Task.sleep(for: .milliseconds(20))
        }
        await live.stop()
        try lock(file, false)
        try RecordChoiceFile.save(.notChosen, in: directory)
    }

    @Test func leavingOutLastsWhenNoNewFileCanBeWritten() throws {
        let directory = try folder()
        let files = FileManager.default
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? files.removeItem(at: directory)
        }
        let control = try switchedOn(in: directory)
        try RecordChoiceFile.save(.everyWindow, in: directory)
        #expect(
            try asANewProcess(directory) {
                try RecordingControl(dataDirectory: $0).read().visualTrial.saveEveryWindow
            }
        )
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)

        #expect(try !control.read().visualTrial.saveEveryWindow)
        try asANewProcess(directory) { copy in
            let saved = try String(
                contentsOf: RecordingControl(dataDirectory: copy).fileURL,
                encoding: .utf8
            )
            #expect(saved.contains("saveEveryWindow"))
            #expect(RecordChoiceFile.read(in: copy) == .privateWindowsLeftOut)
            #expect(
                try !RecordingControl(dataDirectory: copy).read().visualTrial.saveEveryWindow
            )
        }
    }

    @Test func anInterruptedChoiceIsFinishedLater() throws {
        let directory = try folder(
            config: #"{"recordPrivateWindows": true, "excludedHosts": ["a.example"]}"#
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)

        try asANewProcess(directory) { copy in
            let file = ConfigFile.url(in: copy)
            var settings = try UserSettings.decode(from: Data(contentsOf: file))
            #expect(settings.recordPrivateWindows == true)
            try RecordChoiceFile.finish(in: copy)
            settings = try UserSettings.decode(from: Data(contentsOf: file))
            #expect(settings.recordPrivateWindows == false)
            #expect(settings.excludedHosts == ["a.example"])
        }
    }

    @Test func finishingChangesNothingWithoutThatChoice() throws {
        let text = #"{"recordPrivateWindows": true}"#
        let directory = try folder(config: text)
        defer { try? FileManager.default.removeItem(at: directory) }
        for choice in [nil, RecordChoice.notChosen, .everyWindow] {
            if let choice { try RecordChoiceFile.save(choice, in: directory) }
            try RecordChoiceFile.finish(in: directory)
            #expect(
                try String(contentsOf: ConfigFile.url(in: directory), encoding: .utf8) == text
            )
        }
    }

    @Test(arguments: ["{}", "[]", #"{"choice":"later"}"#, "link"])
    func aDamagedChoiceFinishesNothing(_ choice: String) throws {
        let text = #"{"recordPrivateWindows": true}"#
        let directory = try folder(config: text)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = RecordChoiceFile.url(in: directory)
        if choice == "link" {
            try FileManager.default.createSymbolicLink(
                at: file,
                withDestinationURL: ConfigFile.url(in: directory)
            )
        } else {
            try Data(choice.utf8).write(to: file)
        }
        #expect(try !recordsPrivate(directory))
        try RecordChoiceFile.finish(in: directory)
        #expect(try String(contentsOf: ConfigFile.url(in: directory), encoding: .utf8) == text)
    }

    @Test func anEmptyChoiceFileIsFinished() throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: RecordChoiceFile.url(in: directory))
        try RecordChoiceFile.finish(in: directory)
        let data = try Data(contentsOf: ConfigFile.url(in: directory))
        #expect(try UserSettings.decode(from: data).recordPrivateWindows == false)
    }

    @Test func finishingWaitsForNobodyWhenNothingHasToChange() throws {
        for text in [nil, "{}", #"{"recordPrivateWindows": false}"#] {
            let directory = try folder(config: text)
            defer { try? FileManager.default.removeItem(at: directory) }
            try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
            try ProcessLock.withConfigurationLock(in: directory) {
                try RecordChoiceFile.finish(in: directory, waitingUpTo: 0)
            }
        }
    }

    @Test func aMissingSettingsFileNeedsNoFinish() throws {
        let directory = try folder(config: "{}")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try ConfigFile.load(dataDirectory: directory)
        try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
        try FileManager.default.removeItem(at: ConfigFile.url(in: directory))
        try RecordChoiceFile.finish(in: directory)
        #expect(!ConfigFile.exists(in: directory))
    }

    @Test func theSwitchCountsOnlyWithTheChoiceMadeInRecall() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let control = try switchedOn(in: directory)

        #expect(try !control.read().visualTrial.saveEveryWindow)
        for choice in [RecordChoice.notChosen, .privateWindowsLeftOut] {
            try RecordChoiceFile.save(choice, in: directory)
            #expect(try !control.read().visualTrial.saveEveryWindow)
        }
        try RecordChoiceFile.save(.everyWindow, in: directory)
        let state = try control.read()
        #expect(state.visualTrial.saveEveryWindow)
        #expect(state.visualTrial.steadySampling && state.callMode && !state.paused)
    }

    @Test func withoutTheChoiceOnlyThisSwitchIsDropped() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = try switchedOn(in: directory).read()

        #expect(state.visualTrial == VisualTrial(steadySampling: true))
        #expect(state.callMode && !state.paused && state.visualRecordEnabled)
    }

    @Test func anotherSwitchDoesNotSaveThisOneWithoutTheChoice() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let control = try switchedOn(in: directory)
        try control.update { $0.callMode = false }

        try RecordChoiceFile.save(.everyWindow, in: directory)
        #expect(try !control.read().visualTrial.saveEveryWindow)
    }

    @Test(arguments: ["", "{}", "[]", #"{"choice":"later"}"#, #"{"choice":true}"#])
    func aDamagedChoiceLeavesPrivateWindowsOut(_ text: String) throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        let control = try switchedOn(in: directory)
        try Data(text.utf8).write(to: RecordChoiceFile.url(in: directory))

        #expect(RecordChoiceFile.read(in: directory) == .privateWindowsLeftOut)
        #expect(try !control.read().visualTrial.saveEveryWindow)
        #expect(try !recordsPrivate(directory))
    }

    @Test func aLinkIsNotAChoice() throws {
        let directory = try folder()
        let elsewhere = try folder()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        try RecordChoiceFile.save(.everyWindow, in: elsewhere)
        try FileManager.default.createSymbolicLink(
            at: RecordChoiceFile.url(in: directory),
            withDestinationURL: RecordChoiceFile.url(in: elsewhere)
        )
        #expect(RecordChoiceFile.read(in: directory) == .privateWindowsLeftOut)
    }

    @Test func aSettingMadeByHandCountsUntilPrivateWindowsAreLeftOut() throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(try recordsPrivate(directory))
        for choice in [RecordChoice.notChosen, .everyWindow] {
            try RecordChoiceFile.save(choice, in: directory)
            #expect(try recordsPrivate(directory))
        }
        try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
        #expect(try !recordsPrivate(directory))
        #expect(try !ConfigFile.BrowserAudio(dataDirectory: directory).privateWindows)
    }

    @Test func leavingOutChangesOnlyThatSetting() throws {
        let directory = try folder(
            config: #"{"recordPrivateWindows": true, "excludedHosts": ["a.example"]}"#
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        try ConfigFile.leavePrivateWindowsOut(in: directory)

        let data = try Data(contentsOf: ConfigFile.url(in: directory))
        let settings = try UserSettings.decode(from: data)
        #expect(settings.recordPrivateWindows == false)
        #expect(settings.excludedHosts == ["a.example"])
    }

    @Test func leavingOutWritesNoSettingsFileWhereNoneIsNeeded() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try ConfigFile.leavePrivateWindowsOut(in: directory)
        #expect(!ConfigFile.exists(in: directory))
    }

    @Test func leavingOutCountsAtOnceEvenWhenItCannotBeSaved() throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        let file = RecordChoiceFile.url(in: directory)
        defer {
            try? lock(file, false)
            try? RecordChoiceFile.save(.notChosen, in: directory)
            try? FileManager.default.removeItem(at: directory)
        }
        let control = try switchedOn(in: directory)
        try RecordChoiceFile.save(.everyWindow, in: directory)
        #expect(try control.read().visualTrial.saveEveryWindow)

        try lock(file)
        #expect(throws: (any Error).self) {
            try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
        }
        #expect(try !control.read().visualTrial.saveEveryWindow)
        #expect(try !recordsPrivate(directory))

        try lock(file, false)
        try RecordChoiceFile.save(.everyWindow, in: directory)
        #expect(try control.read().visualTrial.saveEveryWindow)
    }

    @Test func aFailedReturnToNoChoiceStillLeavesTheSwitchOff() throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        let files = FileManager.default
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? RecordChoiceFile.save(.notChosen, in: directory)
            try? files.removeItem(at: directory)
        }
        let control = try switchedOn(in: directory)
        try RecordChoiceFile.save(.everyWindow, in: directory)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        RecordChoiceFile.putBack(nil, in: directory)

        #expect(try !control.read().visualTrial.saveEveryWindow)
        #expect(try recordsPrivate(directory))
    }

    @Test func aRunningCommandFollowsTheChoice() throws {
        let directory = try folder(config: #"{"recordPrivateWindows": true}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = LiveExclusions(try ConfigFile.load(dataDirectory: directory).exclusions)
        let settings = CommandSettings(directory: directory, list: live)
        try settings.refresh()
        #expect(live.current.recordsPrivateWindows && settings.isCurrent)

        try RecordChoiceFile.save(.privateWindowsLeftOut, in: directory)
        #expect(!settings.isCurrent)
        try settings.refresh()
        #expect(!live.current.recordsPrivateWindows)
    }

    @Test func puttingBackNoChoiceRemovesTheFile() throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try RecordChoiceFile.save(.everyWindow, in: directory)
        RecordChoiceFile.putBack(nil, in: directory)
        #expect(RecordChoiceFile.read(in: directory) == nil)
    }

    @Test func theListInUseLeavesPrivateWindowsOutAndTellsItsReaders() {
        var list = ExclusionList.defaults
        list.recordsPrivateWindows = true
        let live = LiveExclusions(list)
        let before = live.version
        let told = Told()
        _ = live.observe { told.add() }

        live.leavePrivateWindowsOut()

        #expect(live.current == .defaults)
        #expect(live.version == before + 1 && told.count == 1)
    }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func add() { lock.withLock { calls += 1 } }
}
