import Foundation
import RecallCore
import RecallKit
import Testing

@testable import RecallApp

private let steadyLine =
    "Saves a picture of each display every second, with the pointer, even when nothing changes. Uses more disk and energy, so older video is removed sooner."

private let browserLine =
    "Records a browser window even when its address can’t be checked, so it may save sites you excluded. That video stays on this Mac and is never exported or shared with a model. Exclusions Recall can check still apply. This switch doesn’t add windows of Firefox, or of apps Recall recognizes as built on it."

private let notesLine =
    "With either trial on, Recall can save encrypted lists of app identifiers, including background apps, to check whether images can be shared. It can also save when and why a picture was skipped."

private func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-steady-sampling-tests-\(UUID().uuidString)")
}

private func flat(_ entries: [MenuEntry]) -> [MenuEntry] {
    entries.flatMap { entry -> [MenuEntry] in
        if case .submenu(_, let children) = entry { return flat(children) }
        return [entry]
    }
}

private func steadyButton(_ state: MenuState) -> MenuButton? {
    flat(SettingsSection.steadyTrialEntries(for: state)).compactMap {
        if case .button(let button) = $0, button.action == .control(.toggleSteadySampling) {
            return button
        }
        return nil
    }.first
}

private func savedFile(_ control: RecordingControl) throws -> [String: Any] {
    let data = try Data(contentsOf: control.fileURL)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@MainActor
@Test func steadySamplingIsOffAndUncheckedByDefault() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = AppController(control: RecordingControl(dataDirectory: folder))

    #expect(controller.state.control.visualTrial == .off)
    #expect(try controller.control.read().visualTrial == .off)
    let button = try #require(steadyButton(MenuState()))
    #expect(button.title == "Steady Video Sampling")
    #expect(!button.isChecked)
    #expect(button.isEnabled)
    #expect(steadyButton(controller.state)?.isChecked == false)
}

@MainActor
@Test func toggleSteadySamplingWritesOnlyTheSteadySwitchToControlJSON() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let control = RecordingControl(dataDirectory: folder)
    let before = RecordingState(paused: false, callMode: true, visualRecordEnabled: false)
    try control.write(before)
    let controller = AppController(control: control)
    var changes = 0
    controller.onChange = { _ in changes += 1 }

    try controller.perform(.toggleSteadySampling)

    let saved = try control.read()
    #expect(saved.visualTrial.steadySampling)
    #expect(!saved.visualTrial.keepUnreadAddressLocally)
    #expect(saved.paused == before.paused)
    #expect(saved.callMode == before.callMode)
    #expect(saved.visualRecordEnabled == before.visualRecordEnabled)
    #expect(controller.state.control == saved)
    #expect(changes == 1)
    let trial = try #require(try savedFile(control)["visualTrial"] as? [String: Bool])
    #expect(trial["steadySampling"] == true)
    #expect(trial["keepUnreadAddressLocally"] != true)
    #expect(steadyButton(controller.state)?.isChecked == true)
}

@MainActor
@Test func toggleSteadySamplingTwiceRemovesTheTrialFromControlJSON() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let control = RecordingControl(dataDirectory: folder)
    let before = RecordingState(paused: false, callMode: true, visualRecordEnabled: false)
    try control.write(before)
    let controller = AppController(control: control)

    try controller.perform(.toggleSteadySampling)
    try controller.perform(.toggleSteadySampling)

    #expect(try savedFile(control)["visualTrial"] == nil)
    #expect(try control.read() == before)
    #expect(controller.state.control.visualTrial == .off)
    #expect(steadyButton(controller.state)?.isChecked == false)
}

@Test func theSteadyToggleSitsInTheRecordingSectionUnderVideo() {
    var state = MenuState()
    state.control = RecordingState(callMode: true, visualRecordEnabled: true)
    state.recordsPrivateWindows = true

    #expect(
        SettingsSection.recording.entries(for: state) == [
            .button(
                MenuButton(
                    title: "Save Screen Video",
                    action: .control(.toggleVisualRecord),
                    isChecked: true
                )
            ),
            .info(
                "When off, screen text is still saved, except from apps Recall can only read as a picture."
            ),
            .button(
                MenuButton(
                    title: "Steady Video Sampling",
                    action: .control(.toggleSteadySampling),
                    isChecked: false
                )
            ),
            .info(steadyLine),
            .button(
                MenuButton(
                    title: "Keep Browser Video Without an Address",
                    action: .control(.toggleKeepUnreadAddressLocally),
                    isChecked: false
                )
            ),
            .info(browserLine),
            .info(notesLine),
        ]
    )
    #expect(
        SettingsSection.steadyTrialEntries(for: state) == [
            .button(
                MenuButton(
                    title: "Steady Video Sampling",
                    action: .control(.toggleSteadySampling),
                    isChecked: false
                )
            ),
            .info(steadyLine),
        ]
    )
}

@MainActor
@Test func eachTrialToggleFlipsOnlyItsOwnSwitch() throws {
    for (action, expected) in [
        (ControlAction.toggleSteadySampling, VisualTrial(steadySampling: true)),
        (.toggleKeepUnreadAddressLocally, VisualTrial(keepUnreadAddressLocally: true)),
    ] {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let control = RecordingControl(dataDirectory: folder)
        let before = RecordingState(paused: false, callMode: true, visualRecordEnabled: false)
        try control.write(before)
        let controller = AppController(control: control)

        try controller.perform(action)
        var after = before
        after.visualTrial = expected
        #expect(try control.read() == after)

        try controller.perform(action)
        #expect(try control.read() == before)
        #expect(try savedFile(control)["visualTrial"] == nil)
    }
}

@Test func theBrowserTrialToggleIsOffByDefaultAndFollowsTheState() {
    let browser = { (state: MenuState) in
        flat(SettingsSection.recording.entries(for: state)).compactMap { entry -> MenuButton? in
            if case .button(let button) = entry,
                button.action == .control(.toggleKeepUnreadAddressLocally)
            {
                return button
            }
            return nil
        }.first
    }
    var on = MenuState()
    on.control.visualTrial.keepUnreadAddressLocally = true

    #expect(browser(MenuState())?.isChecked == false)
    #expect(browser(on)?.isChecked == true)
    #expect(steadyButton(on)?.isChecked == false)
}
