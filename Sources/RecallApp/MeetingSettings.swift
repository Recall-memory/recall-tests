import AppKit
import SwiftUI

struct MeetingSettings: View {
    let controller: MeetingController
    let manual: Bool
    let caption: String?
    var mark: SettingsMark?
    let review: (MeetingReview) -> Void
    static let soundNote =
        "Recall can add sound from the entire meeting app, including other windows. This may include other people. Get their consent first. Zoom asks every time, and its notes use only your microphone until the call is confirmed. Google Meet, in Chrome and Safari, also asks every time. If your settings leave out the sound of private windows, its notes use only your microphone, because Recall can’t always tell if a hidden browser window is private. Then there is no offer while the microphone is off. If your settings include the sound of private windows, Recall records sound from every tab in that browser, private windows too, until the call ends. Another call in that browser can keep it going."

    var body: some View {
        Section("Meeting notes") {
            Text(
                "Choose which apps can offer notes. Recall checks local microphone activity and call status. No bot joins your call."
            )
            .foregroundStyle(.quiet)
            .marked(.meetingNotes, mark)
            if #available(macOS 14.2, *) {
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
                    .modifier(ThemeControl())
                }
                Text(Self.soundNote)
                    .foregroundStyle(.quiet)
                Text(
                    "Detection can miss a call or mistake an audio check for a meeting. If confirmation is lost, automatic audio stops. Normal Recall recording continues."
                )
                .foregroundStyle(.quiet)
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
                    .foregroundStyle(.quiet)
                } else if let offer = controller.status.offer {
                    MeetingOfferActions(offer: offer) { controller.respond(to: offer, accept: $0) }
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
                    .foregroundStyle(.quiet)
                }
                Text(
                    "Requires an active, unlocked recording and existing permissions. Review the transcript and add names in the Recall menu after the meeting."
                )
                .foregroundStyle(.quiet)
            } else {
                Text("Meeting detection requires macOS 14.2 or later.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MeetingOfferActions: View {
    let offer: MeetingOffer
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Take notes for \(offer.endpoint.app.displayName)?", systemImage: "waveform")
                .font(.headline)
            Text(offer.explanation)
            HStack {
                Button("Skip") { answer(false) }
                    .help("Dismiss for this meeting. Normal recording continues.")
                Spacer()
                Button("Take Notes") { answer(true) }
                    .modifier(ThemeProminent())
                    .help("Use this meeting only. Stop anytime in the Recall menu.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class MeetingPrompt {
    private var visible: UUID?
    private var panel: NSPanel?

    func show(_ offer: MeetingOffer?, answer: @escaping (MeetingOffer, Bool) -> Void) {
        guard visible != offer?.id else { return }
        dismiss()
        guard let offer, let frame = NSScreen.main?.visibleFrame else { return }
        let view = NSHostingView(
            rootView:
                MeetingOfferActions(offer: offer) { answer(offer, $0) }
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
        visible = offer.id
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
