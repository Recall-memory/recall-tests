import Foundation
import RecallCore
import RecallProcessTestSupport
import Testing
import os

@testable import RecallKit

private struct Rig {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-after-the-stop-\(UUID().uuidString)")
    let sound = LifecycleSource(name: "Audio")
    let discards = OSAllocatedUnfairLock<[Date?]>(initialState: [])
    let live: LiveSources
    let control: RecordingControl

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        control = RecordingControl(dataDirectory: folder)
        try control.write(RecordingState())
        live = LiveSources(
            sources: [sound],
            onDiscard: { [discards] request in discards.withLock { $0.append(request) } },
            stopWait: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func pause(_ paused: Bool) throws { try control.update { $0.paused = paused } }
}

@Test func pausesAndDeleteRequestsStillArriveAfterRecordingHasStopped() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await rig.live.start(control: rig.control)
    await rig.live.stopButFollowRequests()
    let stopped = await rig.sound.events
    #expect(stopped.last == "stop")

    try rig.pause(true)
    try await waitUntil("the pause to arrive") { await rig.sound.lastApplied?.paused == true }

    let request = Date(timeIntervalSince1970: 1_800_000_000)
    try rig.control.update { $0.discardBuffersRequestedAt = request }
    try await waitUntil("the delete to be confirmed") {
        rig.discards.withLock { $0 } == [request]
    }

    try rig.pause(false)
    try rig.control.update { $0.discardBuffersRequestedAt = request + 1 }
    try await waitUntil("the second delete to be confirmed") {
        rig.discards.withLock { $0 } == [request, request + 1]
    }
    #expect(await rig.sound.lastApplied?.paused == true)
    #expect(await rig.sound.count("start") == 1)
}

@Test func whatWasAskedDuringTheStopIsNotMissed() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await rig.live.start(control: rig.control)
    await rig.live.stop()
    let request = Date(timeIntervalSince1970: 1_800_000_000)
    try rig.control.update {
        $0.paused = true
        $0.discardBuffersRequestedAt = request
    }

    await rig.live.followRequestsWhileStopped()

    #expect(rig.discards.withLock { $0 } == [request])
    try await waitUntil("the pause to arrive") { await rig.sound.lastApplied?.paused == true }
}

@Test func aShortPauseDuringTheStopIsNotMissed() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await rig.live.start(control: rig.control)
    await rig.sound.holdNextStop()
    let stopping = Task { await rig.live.stopButFollowRequests() }
    await rig.sound.waitUntilStopIsEntered()

    try rig.pause(true)
    try await waitUntil("the pause to arrive") { await rig.sound.lastApplied?.paused == true }
    try rig.pause(false)
    await rig.sound.releaseStop()
    await stopping.value

    #expect(await rig.sound.lastApplied?.paused == true)
}

@Test(arguments: ["system not answering", "system still closing"])
func soundThatIsStillOnAfterTheStopIsNamed(_ line: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await rig.live.start(control: rig.control)
    await rig.sound.say(line)
    await rig.live.stopButFollowRequests()

    let report = await rig.live.report()
    #expect(!report.running)
    #expect(report.stillStopping == ["Audio"])
    #expect(report.trouble.isEmpty)

    await rig.sound.say("off")
    #expect(await rig.live.report().stillStopping.isEmpty)
}

@Test func recordingThatStartsAgainFollowsTheSwitchesAsBefore() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await rig.live.start(control: rig.control)
    await rig.live.stop()
    await rig.live.followRequestsWhileStopped()
    await rig.live.start(control: rig.control)

    try rig.pause(true)
    try await waitUntil("the pause to arrive") { await rig.sound.lastApplied?.paused == true }
    try rig.pause(false)
    try await waitUntil("the resume to arrive") { await rig.sound.lastApplied?.paused == false }
    await rig.live.stop()
}

@MainActor
@Test(arguments: [false, true])
func aStopThatFollowsRequestsDoesNotStartAgainAfterSleep(asleepFirst: Bool) async throws {
    let rig = try LifecycleRig()
    await rig.started()
    if asleepFirst { await rig.send(.sleep) }

    await rig.coordinator.stopSourcesButFollowRequests()?.value
    if !asleepFirst { await rig.send(.sleep) }
    await rig.send(.wake)
    await rig.send(.lock)
    await rig.send(.unlock)
    #expect(await rig.source.count("start") == 1)
    #expect(!rig.coordinator.running)

    try rig.control.update { $0.paused = true }
    try await waitUntil("the pause to arrive") { await rig.source.lastApplied?.paused == true }
    #expect(await rig.source.count("start") == 1)
    await rig.finish()
}

@MainActor
@Test func aQuitWaitsForAPauseMadeAfterTheStop() async throws {
    let rig = try LifecycleRig()
    await rig.started()
    await rig.coordinator.stopSourcesButFollowRequests()?.value
    try rig.control.update { $0.paused = true }

    rig.coordinator.stopSources()
    await rig.coordinator.idle()

    #expect(await rig.source.lastApplied?.paused == true)
    await rig.finish()
}
