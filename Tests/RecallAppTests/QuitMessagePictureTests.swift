import AppKit
import Foundation
import RecallTestSupport
import Testing

@testable import RecallApp
@testable import RecallKit

@MainActor
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RECALL_QUIT_PICTURE"] != nil),
    .timeLimit(.minutes(3))
)
func theQuitMessageFitsASmallScreen() throws {
    let folder = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RECALL_QUIT_PICTURE"])
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let longest = [
        DriveCopiesLeft.deleteNote,
        DeletionReport.driveNotAskedNote,
        "A backup may still hold what you deleted. Check the backup files in Recall’s data folder.",
        "Recall could not tell whether the last page from before that time was still open, so it "
            + "was kept. To be sure it goes, delete back to when Recall first saved it.",
    ]
    let smallest = NSSize(width: 1024, height: 600)
    for (name, stays) in [("usual", []), ("longest", longest)] {
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let alert = DeleteDialogs.stillDeletingAlert(stays: stays)
            alert.window.appearance = NSAppearance(named: appearance)
            alert.layout()
            let view = try #require(alert.window.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("quit-\(name)-\(look).png"))
            let size = alert.window.frame.size
            print("QUIT MESSAGE \(name) \(look): \(Int(size.width)) x \(Int(size.height)) points")
            #expect(size.width <= smallest.width && size.height <= smallest.height)
            for button in alert.buttons {
                let place = button.convert(button.bounds, to: view)
                print("  \(button.title): \(place)")
                #expect(view.bounds.contains(place))
            }
        }
    }
}
