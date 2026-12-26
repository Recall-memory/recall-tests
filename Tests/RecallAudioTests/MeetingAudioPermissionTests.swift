import Foundation
import Testing

@testable import RecallAudio

struct MeetingAudioPermissionTests {
    private let app = ListedApp(processID: 10, bundleID: "com.example.meeting")

    @Test func renewalExpiresWithoutAStopTask() {
        let clock = TestClock(Date())
        let permission = MeetingAudioPermission(now: { clock.instant })
        permission.useManual(false)
        permission.renew(app)
        let generation = permission.generation
        #expect(permission.allows(generation))
        clock.set(clock.wall(at: 3))
        #expect(!permission.allows(generation))
        #expect(permission.approvedApp == nil)
        permission.renew(app)
        #expect(!permission.allows(generation))
        #expect(permission.allows(permission.generation))
    }

    @Test func aBlockedSiteIsRememberedUntilTheNextStart() {
        let permission = MeetingAudioPermission()
        permission.useManual(false)
        permission.renew(app)
        permission.end(generation: permission.generation + 1, isBlockedSite: true)
        #expect(!permission.isBlocked(10))
        permission.end(generation: permission.generation)
        #expect(!permission.isBlocked(10))
        permission.renew(app)
        permission.end(generation: permission.generation, isBlockedSite: true)
        #expect(permission.isBlocked(10) && !permission.isBlocked(11))
        #expect(!permission.renew(app, continuing: true))
        permission.setSuspended(true, discarding: true)
        permission.setSuspended(false, discarding: true)
        #expect(permission.isBlocked(10))
        permission.renew(app)
        #expect(!permission.isBlocked(10))
    }

    @Test func aBlockedSiteInTheLastLookIsRemembered() throws {
        let permission = MeetingAudioPermission()
        permission.useManual(false)
        permission.renew(app)
        let generation = try #require(permission.finish())
        #expect(!permission.isBlocked(10))
        permission.end(generation: generation, isBlockedSite: true)
        #expect(permission.isBlocked(10))
        #expect(!permission.isEnding)
    }

    @Test func replacementAndRevocationInvalidateHeldWork() {
        let permission = MeetingAudioPermission()
        permission.useManual(false)
        permission.renew(app)
        let generation = permission.generation
        permission.renew(ListedApp(processID: 11, bundleID: app.bundleID))
        #expect(!permission.allows(generation))
        let replacement = permission.generation
        permission.end()
        #expect(!permission.allows(replacement))
    }

    @Test func repeatedRenewalPreservesCurrentWork() {
        let permission = MeetingAudioPermission()
        permission.useManual(false)
        permission.renew(app)
        let generation = permission.generation
        permission.renew(app)
        #expect(permission.generation == generation)
        #expect(permission.allows(generation))
    }

    @Test func manualCallModeIgnoresMeetingRevocation() {
        let permission = MeetingAudioPermission()
        let generation = permission.generation
        permission.renew(app)
        permission.end()
        #expect(permission.allows(generation))
        permission.useManual(false)
        #expect(!permission.allows(generation))
        #expect(!permission.allows(permission.generation))
    }

    private func automaticInput(clock: TestClock) -> (SystemAudioInput, FakeSystemAudioSource) {
        let source = FakeSystemAudioSource(apps: [app])
        let input = SystemAudioInput(
            silencedApps: { AudioSilence(bundleIDs: []) },
            source: source,
            runningApps: { source.listed },
            now: { clock.instant },
            refreshInterval: nil
        )
        input.meeting.useManual(false)
        input.meeting.renew(app)
        return (input, source)
    }

    @Test func expiryDuringValidationPreventsStorage() {
        let clock = TestClock(Date())
        let (input, source) = automaticInput(clock: clock)
        let permission = input.savePermission(generation: input.bufferedGeneration)
        source.onNextPermissionCheck { clock.set(clock.wall(at: 2.5)) }
        #expect(!permission.allows())
        #expect(input.meeting.approvedApp == nil)
    }

    @Test func failedValidationRevokesOnlyTheValidatedLease() {
        let (input, source) = automaticInput(clock: TestClock(Date()))
        let permission = input.savePermission(generation: input.bufferedGeneration)
        source.setPermission(.missing("Screen Recording"))
        #expect(!permission.allows())
        #expect(input.meeting.approvedApp == nil)

        input.meeting.renew(app)
        let second = input.savePermission(generation: input.bufferedGeneration)
        let replacement = ListedApp(processID: 11, bundleID: app.bundleID)
        source.onNextPermissionCheck { input.meeting.renew(replacement) }
        #expect(!second.allows())
        #expect(input.meeting.approvedApp == replacement)
    }

    @Test func aHeartbeatCannotReviveADeniedExpiredOrReplacedCall() {
        let clock = TestClock(Date())
        let permission = MeetingAudioPermission(now: { clock.instant })
        permission.useManual(false)
        #expect(!permission.renew(app, continuing: true))
        #expect(permission.renew(app))
        #expect(permission.renew(app, continuing: true))
        permission.end()
        #expect(!permission.renew(app, continuing: true))
        permission.renew(app)
        clock.set(clock.wall(at: 3))
        #expect(!permission.renew(app, continuing: true))
        let replacement = ListedApp(processID: 11, bundleID: app.bundleID)
        permission.renew(replacement)
        #expect(!permission.renew(app, continuing: true))
        #expect(permission.approvedApp == replacement)
    }

    @Test func everyPrivacyStopClosesTheEndingOfACall() throws {
        let stops: [(MeetingAudioPermission, Int) -> Void] = [
            { permission, _ in permission.end() },
            { permission, generation in permission.end(generation: generation) },
            { permission, generation in permission.closeEnding(generation: generation) },
            { permission, _ in permission.setSuspended(true, discarding: false) },
            { permission, _ in permission.setSuspended(false, discarding: true) },
            { permission, _ in permission.useManual(true) },
        ]
        for stop in stops {
            let permission = MeetingAudioPermission()
            permission.useManual(false)
            permission.renew(app)
            let generation = try #require(permission.finish())
            #expect(!permission.allows(generation))
            #expect(permission.approvedApp == nil)
            #expect(!permission.renew(app, continuing: true))
            permission.end(generation: generation + 5)
            permission.closeEnding(generation: generation + 5)
            #expect(permission.allows(generation, ending: true))
            #expect(!permission.allows(generation + 1, ending: true))
            stop(permission, generation)
            #expect(!permission.allows(generation, ending: true))
            #expect(permission.endingThrough(generation: generation) == nil)
            #expect(permission.finish() == nil)
        }
    }

    @Test func staleSaveCannotBorrowManualPermission() {
        let (input, _) = automaticInput(clock: TestClock(Date()))
        let generation = input.bufferedGeneration
        let permission = input.savePermission(generation: generation)
        input.meeting.end()
        input.meeting.useManual(true)
        #expect(!permission.allows())
        #expect(!input.savePermission(generation: generation).allows())
        #expect(input.savePermission(generation: input.bufferedGeneration).allows())
    }
}
