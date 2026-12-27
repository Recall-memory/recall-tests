import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

@Test func browserAudioShowsLoadedAndSavedSettingsSeparately() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = ConfigFile.url(in: directory)
    func prompt(_ control: RecordingState?) throws -> BrowserAudioPrompt {
        BrowserAudioPrompt(
            saved: try ConfigFile.BrowserAudio(dataDirectory: directory),
            loaded: .defaults,
            control: control
        )
    }
    let blocked = try prompt(nil)
    #expect(blocked.action == nil)
    #expect(blocked.details.contains("recordPrivateWindows"))
    #expect(blocked.details.contains("Call mode status is unavailable"))
    try Data(#"{"recordPrivateWindows":true}"#.utf8).write(to: file)
    let available = try prompt(RecordingState())
    let failed = BrowserAudioPrompt(saved: available.saved, loaded: nil, control: RecordingState())
    #expect(failed.action == nil)
    #expect(failed.details.contains("Retry"))
    #expect(!failed.details.contains("Saving leaves this session unchanged"))
    #expect(available.action == "Allow on Next Launch")
    #expect(available.details.contains("excluded site"))
    #expect(available.details.contains("Call mode is off"))
    try available.saved.save(true)
    let pending = try prompt(RecordingState(paused: true, callMode: true))
    let retry = BrowserAudioPrompt(saved: pending.saved, loaded: nil, control: nil)
    #expect(retry.action == "Save Off")
    #expect(retry.details.contains("Retry"))
    #expect(pending.action == "Turn Off on Next Launch")
    #expect(pending.details.contains("This session • opt-in off, private windows off"))
    #expect(pending.details.contains("Saved in config.json • opt-in on, private windows on"))
    #expect(pending.details.contains("Call mode is on. Recording is paused."))
    #expect(pending.details.contains("Quit and reopen"))
    try Data(#"{"recordUnverifiedBrowserAudio":true}"#.utf8).write(to: file)
    #expect(try prompt(nil).action == "Turn Off on Next Launch")
}

@MainActor
@Test func browserAudioServerRollbackReportsUnsavedChanges() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = ConfigFile.url(in: directory)
    let original = Data(
        #"{"recordPrivateWindows":true,"recordUnverifiedBrowserAudio":true,"server":{"enabled":true,"port":4040}}"#
            .utf8
    )
    try original.write(to: file)
    let failure = "Could not start"
    let lock = directory.appendingPathComponent("config.json.lock")
    try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
    let message = AppDelegate.rollbackServerSetting(in: directory, message: failure)
    #expect(message.contains(failure))
    #expect(message.contains("could not save"))
    #expect(message.contains("next launch"))
    #expect(try Data(contentsOf: file) == original)
    try FileManager.default.removeItem(at: lock)
    let restored = AppDelegate.rollbackServerSetting(in: directory, message: failure)
    #expect(restored == failure)
    let config = try ConfigFile.load(dataDirectory: directory)
    #expect(!config.server.isEnabled)
    #expect(config.server.port == 4040)
    #expect(config.exclusions.recordsPrivateWindows)
    #expect(config.exclusions.recordsUnverifiedBrowserAudio)

    try SettingsFileMark.keep(in: directory)
    try FileManager.default.removeItem(at: file)
    let lost = AppDelegate.rollbackServerSetting(in: directory, message: failure)
    #expect(lost == "\(failure)\n\n\(LostSettings.advice)")
    #expect(!FileManager.default.fileExists(atPath: file.path))
}
