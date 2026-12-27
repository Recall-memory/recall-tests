import Foundation
import RecallCore
import RecallKit
import RecallScreen
import Testing

@testable import RecallApp

@MainActor
private final class QuietInput: ContextRangeInput {
    var starts = 0
    func start(_ deliver: @escaping @MainActor (ContextRangeGesture.Input) -> Void) -> Bool {
        starts += 1
        return true
    }
    func stop() {}
    func keyboardIsClear() -> Bool { true }
}

@MainActor
private final class Mac {
    let suite: String
    let defaults: UserDefaults
    var date = Date(timeIntervalSince1970: 1_797_950_000)
    var availability = ContextRangeAvailability.ready
    var log: [String] = []
    var copies: [String] = []
    var menus: [ContextRangeMenu] = []
    var deletedAt: Date?

    init() throws {
        let suite = "recall-marking-\(UUID().uuidString)"
        self.suite = suite
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    func clean() { defaults.removePersistentDomain(forName: suite) }

    var saved: Date? { store.start }

    private var store: ContextRangeStore {
        ContextRangeStore(defaults: defaults) { [weak self] in self?.log.append($0) }
    }

    func launch(input: QuietInput = QuietInput()) -> ContextRangeController {
        let store = store
        menus = []
        let marker = ContextRangeController(
            input: input,
            savedOn: store.isOn,
            saveOn: { store.saveOn($0) },
            savedMark: store.start,
            saveMark: { store.save($0) },
            wasDeleted: { [weak self] in
                ContextRangeStore.wasDeleted(since: $0, lastDelete: self?.deletedAt)
            },
            availability: { [weak self] in self?.availability ?? .starting },
            now: { [weak self] in self?.date ?? .distantPast },
            uptime: { 0 },
            copy: { [weak self] in
                self?.copies.append($0)
                return true
            }
        )
        marker.onChange = { [weak self] in self?.menus.append($0) }
        return marker
    }

    func marking() -> ContextRangeController {
        let marker = launch()
        marker.setEnabled(true)
        marker.toggle()
        return marker
    }
}

@MainActor
struct ContextRangeRestartTests {
    @Test(arguments: [true, false])
    func markingGoesOnFromTheSameStartAfterARestart(quits: Bool) throws {
        let mac = try Mac()
        defer { mac.clean() }
        let start = mac.date
        let before = mac.marking()
        #expect(before.active && mac.saved == start)
        if quits { before.shutdown() }
        #expect(mac.saved == start && mac.log == ["marking on"])

        mac.date += 60
        mac.availability = .starting
        let after = mac.launch()
        after.refreshAvailability()
        #expect(after.enabled && !after.active && after.waiting == start)
        #expect(mac.menus.isEmpty)
        mac.availability = .ready
        after.refreshAvailability()
        #expect(after.active && after.waiting == nil && after.notice == nil)
        #expect(after.state.markedSince == start)
        #expect(mac.menus.last == .marking)
        #expect(mac.log == ["marking on", "marking on"])

        mac.date += 60
        after.toggle()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        #expect(
            mac.copies == [
                "$recall-context from \(formatter.string(from: start)) to "
                    + formatter.string(from: mac.date)
            ]
        )
        #expect(mac.saved == nil && mac.log.last == "marking off")
    }

    @Test(arguments: ["stop", "cancel", "delete", "lock", "pause", "disable"])
    func markingThatEndedDoesNotGoOnAfterARestart(how: String) throws {
        let mac = try Mac()
        defer { mac.clean() }
        let marker = mac.marking()
        mac.date += 5
        switch how {
        case "stop": marker.toggle()
        case "cancel": marker.cancelMarking()
        case "delete": marker.cancel()
        case "lock": marker.suspend()
        case "pause":
            mac.availability = .paused
            marker.refreshAvailability()
        default: marker.setEnabled(false)
        }
        #expect(mac.saved == nil && mac.log == ["marking on", "marking off"])
        marker.shutdown()
        mac.availability = .ready
        let after = mac.launch()
        after.refreshAvailability()
        #expect(after.enabled == (how != "disable"))
        #expect(!after.active && after.notice == nil)
        #expect(mac.log == ["marking on", "marking off"])
    }

    @Test(
        arguments: [
            ("more than 12 hours ago", 12 * 3_600 + 1.0, nil), ("in the future", -1.0, nil),
            ("were deleted", 60.0, 30.0), ("were deleted", 60.0, 0.0),
        ] as [(String, TimeInterval, TimeInterval?)]
    )
    func anOldFutureOrDeletedMarkIsDroppedAndSaysSo(
        reason: String,
        later: TimeInterval,
        deleted: TimeInterval?
    ) throws {
        for whileStarting in [false, true] {
            let mac = try Mac()
            defer { mac.clean() }
            let start = mac.date
            mac.marking().shutdown()
            func change() {
                mac.date = start.addingTimeInterval(later)
                mac.deletedAt = deleted.map { start.addingTimeInterval($0) }
            }
            if !whileStarting { change() }
            let after = mac.launch()
            if whileStarting { change() }
            after.refreshAvailability()
            #expect(after.enabled && !after.active && after.waiting == nil)
            #expect(after.notice?.contains(reason) == true)
            #expect(mac.saved == nil && mac.log == ["marking on", "marking off"])
            #expect(!mac.menus.contains(.marking))
            #expect(mac.launch().notice == nil)
            after.setEnabled(true)
            #expect(after.notice == nil && !after.active)
        }
    }

    @Test func aMarkJustUnderTwelveHoursOldWithAnEarlierDeleteGoesOn() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let start = mac.date
        mac.marking().shutdown()
        mac.date += 12 * 3_600 - 1
        mac.deletedAt = start.addingTimeInterval(-60)
        let after = mac.launch()
        after.refreshAvailability()
        #expect(after.state.markedSince == start)
    }

    @Test func aPausedRecallStaysPausedAndMarkingWaits() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let start = mac.date
        mac.marking().shutdown()
        mac.availability = .paused
        let after = mac.launch()
        for _ in 0..<3 { after.refreshAvailability() }
        #expect(!after.active && after.waiting == start && after.guidance.contains("paused"))
        after.suspend()
        #expect(!after.active && after.waiting == start)
        after.shutdown()
        #expect(mac.saved == start)
        let next = mac.launch()
        mac.availability = .ready
        next.refreshAvailability()
        #expect(next.state.markedSince == start)
    }

    @Test func aMarkThatWaitsTooLongIsDroppedWhileRecallIsStillPaused() throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.marking().shutdown()
        mac.availability = .paused
        let after = mac.launch()
        after.refreshAvailability()
        #expect(after.waiting != nil && mac.log == ["marking on"])
        mac.date += 12 * 3_600 + 1
        after.refreshAvailability()
        #expect(after.waiting == nil && after.enabled && mac.saved == nil)
        #expect(after.notice?.contains("more than 12 hours ago") == true)
        #expect(mac.log == ["marking on", "marking off"])
    }

    @Test(arguments: ["cancel", "delete", "disable"])
    func aWaitingMarkCanBeDropped(how: String) throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.marking().shutdown()
        mac.availability = .starting
        let after = mac.launch()
        switch how {
        case "cancel": after.cancelMarking()
        case "delete": after.cancel()
        default: after.setEnabled(false)
        }
        #expect(after.waiting == nil && mac.saved == nil && mac.log.last == "marking off")
        #expect((after.notice?.contains("were deleted") == true) == (how == "delete"))
        #expect(after.enabled == (how != "disable"))
        #expect(mac.launch().enabled == (how != "disable"))
        mac.availability = .ready
        after.refreshAvailability()
        #expect(!after.active)
    }

    @Test func aDeleteWhileQuittingStillEndsTheMark() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let marker = mac.marking()
        marker.shutdown()
        marker.cancel()
        #expect(mac.saved == nil && mac.log == ["marking on", "marking off"])
    }

    @Test func startingWhileAMarkWaitsContinuesItInsteadOfCopying() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let start = mac.date
        mac.marking().shutdown()
        mac.date += 60
        let after = mac.launch()
        after.toggle()
        #expect(after.state.markedSince == start && mac.copies.isEmpty)
    }

    @Test func ownWindowsFollowMarkingAgainAfterARestart() async throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.marking().shutdown()
        let fixture = try PanelSearchFixture()
        defer { fixture.clean() }
        let recorder = OwnWindowRecorder(context: fixture.context, windows: OwnWindows())
        try await recorder.start()
        var control = RecordingState()
        control.ownWindows = .whileMarking
        await recorder.apply(control)
        let scene = OwnWindowScene()
        scene.recorder = recorder

        mac.availability = .starting
        let after = mac.launch()
        after.onChange = { scene.setMarking($0 == .marking) }
        after.refreshAvailability()
        #expect(await recorder.statusLine() == "waiting for Marking")
        mac.availability = .ready
        after.refreshAvailability()
        #expect(await recorder.statusLine() == "on, none open that can be recorded")
        after.toggle()
        #expect(await recorder.statusLine() == "waiting for Marking")
    }

    @Test func theMarkerStaysOnUntilItIsTurnedOff() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let first = mac.launch()
        first.refreshAvailability()
        #expect(!first.enabled)
        first.shutdown()
        #expect(!mac.launch().enabled)

        first.setEnabled(true)
        first.shutdown()
        for _ in 0..<2 {
            let next = mac.launch()
            #expect(next.enabled && !next.active && next.waiting == nil && next.notice == nil)
            next.refreshAvailability()
            #expect(next.available && mac.menus.last == .ready)
            next.shutdown()
        }

        mac.launch().setEnabled(false)
        #expect(!mac.launch().enabled)
        #expect(mac.defaults.object(forKey: ContextRangeStore.onKey) == nil)
    }

    @Test func withoutAccessibilityTheMarkerWaitsAndStaysOn() throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.launch().setEnabled(true)
        mac.availability = .needsAccessibility
        let input = QuietInput()
        let after = mac.launch(input: input)
        #expect(input.starts == 0)
        after.refreshAvailability()
        #expect(after.enabled && !after.available && input.starts == 0)
        #expect(after.guidance.contains("Accessibility"))
        after.shutdown()

        mac.availability = .ready
        let next = mac.launch(input: input)
        #expect(input.starts == 0)
        next.refreshAvailability()
        #expect(next.available && input.starts == 1)
    }

    @Test(arguments: ["yes", 7, Date(timeIntervalSince1970: 0)] as [any Sendable])
    func aDamagedValueMeansOff(_ value: any Sendable) throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.defaults.set(value, forKey: ContextRangeStore.onKey)
        #expect(!mac.launch().enabled)
    }

    @Test func anOpenMarkFromAnOlderVersionKeepsTheMarkerOn() throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.defaults.set(mac.date, forKey: ContextRangeStore.key)
        mac.date += 60
        let after = mac.launch()
        after.refreshAvailability()
        #expect(after.active)
        after.toggle()
        after.shutdown()
        #expect(mac.launch().enabled)
    }

    @Test(arguments: [true, false])
    func anOldMarkThatCannotGoOnDoesNotTurnTheMarkerOn(whileWaiting: Bool) throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.defaults.set(mac.date, forKey: ContextRangeStore.key)
        mac.availability = .paused
        if !whileWaiting { mac.date += 13 * 3_600 }
        let after = mac.launch()
        #expect(after.enabled == whileWaiting)
        if whileWaiting { mac.date += 13 * 3_600 }
        after.refreshAvailability()
        #expect(!after.enabled && after.waiting == nil && mac.saved == nil)
        #expect(after.notice?.contains("more than 12 hours ago") == true)
        #expect(!mac.launch().enabled)
    }

    @Test func cancellingAnOlderVersionsWaitingMarkKeepsTheMarkerOn() throws {
        let mac = try Mac()
        defer { mac.clean() }
        mac.defaults.set(mac.date, forKey: ContextRangeStore.key)
        mac.availability = .paused
        let after = mac.launch()
        #expect(after.enabled && after.waiting != nil)
        after.cancelMarking()
        #expect(after.enabled && after.waiting == nil && mac.saved == nil)
        after.shutdown()
        #expect(mac.launch().enabled)
    }

    @Test func onlyTheNormalDataFolderKeepsAMark() throws {
        let mac = try Mac()
        defer { mac.clean() }
        let normal = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-marking-\(UUID().uuidString)", isDirectory: true)
        let link = normal.appendingPathExtension("link")
        try FileManager.default.createDirectory(at: normal, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: normal)
        defer { for url in [link, normal] { try? FileManager.default.removeItem(at: url) } }
        func keeps(_ folder: URL, _ defaults: UserDefaults?) -> Bool {
            var log: [String] = []
            let store = ContextRangeStore(for: folder, normalFolder: normal, defaults: defaults) {
                log.append($0)
            }
            store.save(mac.date)
            let kept = store.start == mac.date
            store.save(nil)
            #expect(store.start == nil)
            store.saveOn(true)
            #expect(store.isOn == kept)
            store.saveOn(false)
            #expect(!store.isOn)
            #expect(log == (kept ? ["marking on", "marking off"] : []))
            return kept
        }
        for same in [normal, URL(fileURLWithPath: normal.path), link] {
            #expect(keeps(same, mac.defaults), "\(same.path)")
        }
        #expect(!keeps(normal.appendingPathComponent("other"), mac.defaults))
        #expect(!keeps(normal, nil))
    }
}
