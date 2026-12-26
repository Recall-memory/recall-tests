import AppKit
import SwiftUI

struct MeetingSettings: View {
    let controller: MeetingController
    let manual: Bool
    let caption: String?
    var mark: SettingsMark?
    let review: (MeetingReview) -> Void
    static let anyCallTitle = "Ask about calls in browsers and other apps"
    static let anyCallNote =
        "Recall asks when it notices a call. It records both sides only after you click Record It. After you hang up, it can go on for up to 2 minutes in Safari and many other apps, or up to 30 minutes in Chrome and similar browsers while any tab keeps a connection. Stop Meeting Notes ends it at once. During a call, it also ends after 30 minutes without your microphone, or 2 in Safari and many other apps. In a browser, that’s the sound of every tab: private windows too, even if your settings leave them out, and sites you never record if Recall can’t see them. AI apps connected to Recall can read what was said, also from private windows. Your yes can also cover a call that follows right after. After turning this on, quit Recall and open it again. Off counts at once."
    static let anyCallDetails = [
        "Recall asks when a browser or another app seems to be on a call for about 5 seconds. Two of these signs are enough: your microphone in use, sound playing or, in Chrome and browsers like it, an open call connection. It also asks about apps below that show Off, unless you turned them off yourself. Google Meet can bring up the question either way. To leave out an app or a browser, choose Not for it when Recall asks.",
        "If Recall sees a site you never record in that browser, the sound stops, and Recall usually doesn’t ask about that browser again until 10 minutes after the call. It can’t see a site in a background tab or in a window it can’t read, so that sound gets in. A site you only hide from AI apps is still heard, and AI apps can read that too.",
        "Without your microphone, recording ends by itself: after 30 minutes, or after 2 minutes in Safari and many other apps. Turning this off stops recording a call in a browser, Google Meet too, or in another app. Up to the last 30 seconds can be missing.",
    ]

    static let soundNote =
        "Recall can add sound from the entire meeting app, including other windows. This may include other people. Get their consent first. Zoom asks every time, and its notes use only your microphone until the call is confirmed. Google Meet, in Chrome and Safari, also asks every time. If your settings leave out private windows, its notes use only your microphone, because Recall can’t always tell if a hidden browser window is private. Then there is no offer while the microphone is off. If your settings include private windows, Recall records sound from every tab in that browser, private windows too, until the call ends. Another call in that browser can keep it going."

    static let soundNoteBesideAnyCall =
        "Recall can add sound from the entire meeting app, including other windows. This may include other people. Get their consent first. Zoom asks every time, and its notes use only your microphone until the call is confirmed. Google Meet, in Chrome and Safari, also asks every time, and Recall records sound from every tab in that browser, private windows too. That can go on after the call, for example while another call runs in that browser. Stop Meeting Notes ends it at once. If your settings leave out private windows, the question above comes instead of Meet’s own. If that question never comes for Chrome or Safari because you chose Not for it, Meet’s notes use only your microphone."

    var body: some View {
        Section("Meeting notes") {
            Text(
                "Choose which apps can offer notes. Recall checks local microphone activity and call status. No bot joins your call."
            )
            .foregroundStyle(.secondary)
            .marked(.meetingNotes, mark)
            if #available(macOS 14.2, *) {
                if AnyCall.isOffered {
                    Toggle(
                        Self.anyCallTitle,
                        isOn: Binding(
                            get: { controller.asksAnyCallNextStart },
                            set: { controller.switchAnyCall($0) }
                        )
                    )
                    Text(Self.anyCallNote).foregroundStyle(.secondary)
                    if controller.asksAnyCallNextStart, !controller.offersAnyCall {
                        Label(
                            "Starts after you quit and reopen Recall.",
                            systemImage: "arrow.clockwise"
                        )
                    }
                }
                if controller.offersAnyCall || controller.asksAnyCallNextStart {
                    AnyCallSettings(controller: controller)
                }
                ForEach(MeetingApp.allCases, id: \.self) { app in
                    Picker(
                        app.displayName,
                        selection: Binding(
                            get: { controller.preferences[app] ?? .off },
                            set: { controller.set($0, for: app) }
                        )
                    ) {
                        Text("Off").tag(MeetingPreference.off)
                        Text("Ask me").tag(MeetingPreference.ask)
                        if !app.asksEveryTime {
                            Text("Always during detected calls").tag(MeetingPreference.always)
                        }
                    }
                }
                Text(controller.offersAnyCall ? Self.soundNoteBesideAnyCall : Self.soundNote)
                    .foregroundStyle(.secondary)
                Text(
                    "Detection can miss a call or mistake an audio check for a meeting. If confirmation is lost, automatic audio stops. Normal Recall recording continues."
                )
                .foregroundStyle(.secondary)
                if manual {
                    Label(
                        "Manual Call Mode is on. It can include sound from other apps. Meeting detection is paused.",
                        systemImage: "speaker.wave.2"
                    )
                } else if controller.configured && !controller.monitoring {
                    Label(
                        "Detection is paused. Recall needs an open library, active recording and a confirmed unlocked session.",
                        systemImage: "pause.circle"
                    )
                    Text(
                        "On some Macs this becomes available only after the first normal lock and unlock while Recall is running."
                    )
                    .foregroundStyle(.secondary)
                } else if let offer = controller.status.offer {
                    MeetingOfferActions(
                        offer: offer,
                        never: { controller.neverAsk(for: offer) },
                        answer: { controller.respond(to: offer, accept: $0) }
                    )
                } else if let caption {
                    Text(caption)
                }
                if let episode = controller.status.episode {
                    Button("Stop Meeting Notes") { controller.stop(episode) }
                }
                if let last = controller.status.previous {
                    Button("Review Last Meeting…") { review(last) }
                    Text(
                        "The most recent range is available until you quit, clear history or finish another meeting. Save your edits with Copy Notes."
                    )
                    .foregroundStyle(.secondary)
                }
                Text(
                    "Requires an active, unlocked recording and existing permissions. Review the transcript and add names in the Recall menu after the meeting."
                )
                .foregroundStyle(.secondary)
            } else {
                Text("Meeting detection requires macOS 14.2 or later.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MeetingOfferActions: View {
    let offer: MeetingOffer
    let never: () -> Void
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(offer.question, systemImage: "waveform")
                .font(.headline)
            Text(offer.explanation)
            HStack {
                Button("Skip") { answer(false) }
                    .help("Dismiss for this meeting. Normal recording continues.")
                if offer.isAnyCall {
                    Button("Not for \(offer.endpoint.displayName)") { never() }
                        .help("Recall no longer asks for this app. Change it in Settings.")
                }
                Spacer()
                Button(offer.acceptTitle) { answer(true) }
                    .buttonStyle(.borderedProminent)
                    .help("Use this meeting only. Stop anytime in the Recall menu.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MeetingReminderActions: View {
    let reminder: MeetingReminder
    let keep: () -> Void
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(reminder.question, systemImage: "waveform")
                .font(.headline)
            Text(reminder.explanation)
            HStack {
                Button("Stop Meeting Notes") { stop() }
                Spacer()
                Button("Keep Recording") { keep() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class MeetingPrompt {
    private var visible: UUID?
    private var panel: NSPanel?

    func show(
        _ offer: MeetingOffer?,
        never: @escaping (MeetingOffer) -> Void,
        answer: @escaping (MeetingOffer, Bool) -> Void
    ) {
        show(offer?.id) {
            offer.map { offer in
                MeetingOfferActions(
                    offer: offer,
                    never: { never(offer) },
                    answer: { answer(offer, $0) }
                )
            }
        }
    }

    func remind(
        _ reminder: MeetingReminder,
        keep: @escaping (MeetingReminder) -> Void,
        stop: @escaping (MeetingReminder) -> Void
    ) {
        show(reminder.id) {
            MeetingReminderActions(
                reminder: reminder,
                keep: { keep(reminder) },
                stop: { stop(reminder) }
            )
        }
    }

    private func show(_ id: UUID?, _ content: () -> (some View)?) {
        guard visible != id else { return }
        dismiss()
        guard let id, let content = content(),
            let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        else { return }
        let view = NSHostingView(
            rootView:
                content
                .padding(18).frame(width: min(352, frame.width - 24))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        )
        let size = view.fittingSize
        let rect = NSRect(
            x: frame.maxX - size.width - 14,
            y: frame.maxY - size.height - 12,
            width: size.width,
            height: size.height
        )
        let window = NSPanel(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        window.title = "Recall meeting notes"
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.contentView = view
        window.hasShadow = true
        visible = id
        panel = window
        window.orderFrontRegardless()
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        visible = nil
    }
}

private struct AnyCallSettings: View {
    let controller: MeetingController

    var body: some View {
        Text(MeetingSettings.anyCallDetails.joined(separator: "\n\n")).foregroundStyle(.secondary)
        ForEach(controller.neverAsk.sorted { $0.value < $1.value }, id: \.key) { app in
            HStack {
                Text("Never asks for \(app.value)")
                Spacer()
                Button("Ask Again") { controller.askAgain(for: app.key) }
            }
        }
    }
}
