import Testing

@testable import RecallApp
@testable import RecallKit

@Test func googleDriveCannotBeTurnedOffWhileRetentionOrBackUpRuns() {
    #expect(GoogleDriveWork().canTurnOff)
    #expect(!GoogleDriveWork(isRetentionRunning: true).canTurnOff)
    #expect(!GoogleDriveWork(isBackUpRunning: true).canTurnOff)
}

@Test func retentionAndBackUpDoNotStartWhileGoogleDriveIsTurningOff() {
    #expect(GoogleDriveWork().canStartRetentionOrBackUp)
    #expect(!GoogleDriveWork(isTurningOff: true).canStartRetentionOrBackUp)
    #expect(!GoogleDriveWork(isRetentionRunning: true).canStartRetentionOrBackUp)
    #expect(!GoogleDriveWork(isBackUpRunning: true).canStartRetentionOrBackUp)
}

@MainActor @Test func turningTheOldArchiveOffSaysWhatGoes() {
    for canReachDrive in [true, false] {
        let text = AppDelegate.turnOffText(canReachDrive: canReachDrive)
        #expect(text.contains("also recordings that never reached Google Drive"))
        #expect(text.contains("can’t play recordings that are only on Google Drive"))
        #expect(text.contains("can’t turn it on again"))
        #expect(text.contains("copies of recordings that are still on this Mac"))
        #expect(text.contains("Turn Off, Delete Copies removes") == canReachDrive)
        #expect(text.contains("can’t reach Google Drive to delete them") != canReachDrive)
        #expect(text.contains("Delete hidden app data"))
        #expect(text.contains("old database copies"))
    }
    let lost = AppDelegate.turnOffText(canReachDrive: true, settingsAreMissing: true)
    #expect(lost.contains("choose Cancel and put the old config.json back in"))
    #expect(!lost.contains("raise the limits in config.json"))
    #expect(AppDelegate.leftCopiesText.contains("may still have copies"))
    #expect(AppDelegate.foundNoCopiesText.contains("it deleted nothing"))
}
