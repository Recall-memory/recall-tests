import AppKit
import AVFoundation
import RecallAudio
import RecallCore
import RecallKit
import RecallStorage

extension AppDelegate {
    private var meetingSessionOpen: Bool {
        guard !awayGate.isAway, !awayGate.stopsAudio, !controller.state.isAway,
            !controller.state.isAsleep, controller.state.openFailure == nil,
            controller.state.isDatabaseOpen, databaseWatch?.isStillThere() == true
        else { return false }
        return lifecycleCoordinator.confirmedSession
    }

    static func usesMeetingPreferences(verification: Bool, hooks: Bool) -> Bool {
        !verification && !hooks
    }

    var meetingPreferencesEnabled: Bool {
        Self.usesMeetingPreferences(
            verification: VerificationLaunch.marked,
            hooks: ProcessInfo.processInfo.environment[TestHooks.environmentKey] == "1"
        )
    }

    private var meetingDetectionAvailable: Bool {
        guard #available(macOS 14.2, *), meetingPreferencesEnabled,
            controller.state.phase == .recording, !controller.state.control.paused,
            !controller.state.control.callMode, lifecycleCoordinator.running,
            statusItem.audio != nil, context != nil
        else { return false }
        return meetingSessionOpen
    }

    func makeMeetingController() -> MeetingController {
        let defaults = meetingPreferencesEnabled ? UserDefaults.standard : nil
        let prefix = "meetingNotesPreference."
        var preferences: [MeetingApp: MeetingPreference] = [:]
        if let defaults {
            for app in MeetingApp.allCases {
                if let saved = defaults.string(forKey: prefix + app.rawValue) {
                    preferences[app] = MeetingPreference(rawValue: saved)
                }
            }
        }
        let monitor = MeetingController(
            preferences: preferences,
            eligible: { [weak self] in self?.meetingDetectionAvailable == true },
            micAvailable: { [weak self] in
                guard let self, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                else { return false }
                return AudioCapture(controller.state).recording.contains(.mic)
            },
            micTurnedOff: { [weak self] in
                self?.controller.state.control.microphoneEnabled == false
            },
            access: { [weak self] in
                guard let context = self?.context else { return { nil } }
                return { MeetingAccess(context) }
            },
            save: { app, value in defaults?.set(value.rawValue, forKey: prefix + app.rawValue) },
            addsSound: { [weak self] endpoint in
                guard let context = self?.context, CGPreflightScreenCaptureAccess() else {
                    return false
                }
                return MeetingAccess.soundSource(of: endpoint, in: context) != nil
            },
            leavesOutSound: { [weak self] endpoint in
                guard let context = self?.context else { return false }
                return MeetingAccess.leavesOutSound(
                    of: endpoint.app,
                    in: context.exclusions.current
                )
            },
            renew: { [weak self] endpoint, continuing in
                guard let self, let context, let audio = statusItem.audio,
                    meetingDetectionAvailable, CGPreflightScreenCaptureAccess(),
                    let bundleID = MeetingAccess.soundSource(of: endpoint, in: context)
                else { return false }
                return audio.updateMeetingAudio(
                    bundleID: bundleID,
                    pid: endpoint.pid,
                    continuing: continuing
                )
            },
            waitUnclear: { [weak self] endpoint in
                guard let self, let context, let audio = statusItem.audio,
                    meetingDetectionAvailable, CGPreflightScreenCaptureAccess(),
                    let bundleID = MeetingAccess.soundSource(of: endpoint, in: context)
                else { return false }
                return audio.waitUnclearMeeting(bundleID: bundleID, pid: endpoint.pid)
            },
            endAudio: { [weak self] in self?.statusItem.audio?.endMeetingAudio() },
            finishAudio: { [weak self] report in
                guard let audio = self?.statusItem.audio else {
                    report(false)
                    return {}
                }
                return audio.finishMeetingAudio(report: report)
            },
            finishMicrophone: { [weak self] start, end, report in
                guard let self, let audio = statusItem.audio, let context else {
                    report(false)
                    return {}
                }
                let database = context.database
                let wait = Task.detached(priority: .utility) {
                    report(await audio.writesMicrophone(from: start, until: end, in: database))
                }
                return { wait.cancel() }
            },
            microphoneGap: { [weak self] in self?.statusItem.audio?.openMicrophoneGap }
        )
        monitor.onStatus = { [weak self, weak monitor] status in
            guard let self else { return }
            statusItem.updateMeeting(status)
            meetingPrompt.show(status.offer) { [weak monitor] offer, accept in
                monitor?.respond(to: offer, accept: accept)
            }
        }
        return monitor
    }

    func interruptMeetings(forget: Bool = false) {
        meetings.suspend(forget: forget)
        meetingPrompt.dismiss()
        if forget { meetingNotes.forget() } else { meetingNotes.closeWhileAway() }
    }

    private var isAwayFromMeetings: Bool {
        awayGate.isAway || awayGate.stopsAudio || controller.state.isAway
            || controller.state.isAsleep || !lifecycleCoordinator.confirmedSession
    }

    private func meetingAccess(
        to context: CaptureContext,
        reopening: Bool = false
    ) -> (@MainActor () -> Bool)? {
        guard meetingSessionOpen, canAccess(context),
            let allows = TimelineLocalScreen.notesAccess(to: context, reopening: reopening)
        else { return nil }
        return { [weak self] in
            guard let self, meetingSessionOpen, canAccess(context) else { return false }
            return allows()
        }
    }

    func reopenMeetingNotes(atOnce: Bool = false) {
        guard meetingNotes.holdsNotes, let context,
            let access = meetingAccess(to: context, reopening: true)
        else { return }
        meetingNotes.reopen(
            context: context,
            atOnce: atOnce,
            isAway: { [weak self] in self?.isAwayFromMeetings ?? true },
            canAccess: access
        )
    }

    func reviewMeeting(_ review: MeetingReview) {
        guard let context, meetings.status.previous == review,
            let access = meetingAccess(to: context)
        else { return }
        reopenMeetingNotes(atOnce: true)
        guard !meetingNotes.holdsNotes else { return }
        meetingNotes.show(
            context: context,
            start: review.start,
            end: review.end,
            noticed: review.noticed,
            app: review.app,
            microphoneOnly: review.microphoneOnly,
            soundLost: review.soundLost,
            soundCameLate: review.soundCameLate,
            isIncomplete: { [weak self] in
                self?.meetings.incompleteReviews.contains(review.id) ?? true
            },
            isAway: { [weak self] in self?.isAwayFromMeetings ?? true },
            canAccess: access
        )
    }
}
