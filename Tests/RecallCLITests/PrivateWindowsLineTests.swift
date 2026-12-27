import RecallKit
import Testing

@testable import RecallCLI

@Test func statusSaysWhetherPrivateWindowsAreRecordedAndHowToChangeIt() {
    #expect(
        PrivateWindowsLine.text(configured: false)
            == "Private windows: left out (the default; set \"recordPrivateWindows\": true in "
            + "config.json to record them)"
    )
    #expect(
        PrivateWindowsLine.text(configured: true)
            == "Private windows: recorded (\"recordPrivateWindows\": true in config.json)"
    )
}

@Test func statusSaysWhatWasChosenInSettings() {
    let place = "(chosen in Recall under Settings > Recording)"
    func line(_ configured: Bool, _ choice: RecordChoice?, _ everyWindow: Bool) -> String {
        PrivateWindowsLine.text(configured: configured, choice: choice, everyWindow: everyWindow)
    }
    #expect(
        line(false, .everyWindow, true)
            == "Private windows: in the video, their text left out \(place)"
    )
    #expect(line(true, .everyWindow, true) == "Private windows: recorded \(place)")
    #expect(line(false, .privateWindowsLeftOut, false) == "Private windows: left out \(place)")
    for choice in [RecordChoice.notChosen, .everyWindow, nil] {
        #expect(line(false, choice, false) == PrivateWindowsLine.text(configured: false))
    }
    #expect(line(true, nil, false) == PrivateWindowsLine.text(configured: true))
}

@Test func statusSaysWhenTheRunningAppHasNotPickedUpTheSettingYet() {
    #expect(PrivateWindowsLine.mismatch(configured: true, running: true) == nil)
    #expect(PrivateWindowsLine.mismatch(configured: true, running: nil) == nil)
    #expect(PrivateWindowsLine.mismatch(configured: nil, running: false) == nil)
    #expect(
        PrivateWindowsLine.mismatch(configured: true, running: false)
            == "Private windows: the running app still has them left out. "
            + "To apply config.json, look at the Recall menu. "
            + "Unless it says Pause Not Saved or Choice Not Saved, quit and reopen Recall."
    )
}
