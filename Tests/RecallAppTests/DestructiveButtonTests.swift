import AppKit
import Testing

@testable import RecallApp

@MainActor @Test func aDeleteButtonIsPlainWhereRedCannotBeRead() {
    let button = NSButton(title: "Delete", target: nil, action: nil)
    button.markDestructive()
    if #available(macOS 26, *) {
        #expect(!button.hasDestructiveAction)
    } else {
        #expect(button.hasDestructiveAction)
    }
}

@MainActor @Test func returnNeverAnswersWithTheButtonThatDeletes() throws {
    let alerts = [
        DeleteDialogs.confirmationAlert(minutes: 5), DeleteDialogs.retryAlert("Made up"),
        DeleteDialogs.stillDeletingAlert(),
    ]
    for (alert, word) in zip(alerts, ["Delete", "Try Again", "Quit Anyway"]) {
        alert.layout()
        let button = try #require(alert.buttons.last)
        #expect(button.title == word)
        #expect(button.keyEquivalent.isEmpty)
        #expect(button.hasDestructiveAction == NSButton.showsDestructiveInRed)
        #expect(alert.window.defaultButtonCell !== button.cell)
        #expect(!alert.window.isVisible)
    }
}
