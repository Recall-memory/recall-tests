import RecallCore
import RecallKit
import SwiftUI

enum RecordChoiceState: Equatable {
    case everyWindow
    case asSetInFile
    case privateWindowsLeftOut
    case notChosen

    var choice: RecordChoice? {
        switch self {
        case .everyWindow: .everyWindow
        case .privateWindowsLeftOut: .privateWindowsLeftOut
        case .asSetInFile, .notChosen: nil
        }
    }
}

extension MenuState {
    var savesEveryWindow: Bool { control.visualTrial.saveEveryWindow }
    var savesVideo: Bool { control.visualRecordEnabled && videoIsAllowed }
    var videoShowsEveryWindow: Bool { savesEveryWindow && savesVideo }

    var recordChoiceState: RecordChoiceState {
        if savesEveryWindow { return .everyWindow }
        if recordsPrivateWindows == true { return .asSetInFile }
        switch recordChoice {
        case .privateWindowsLeftOut: return .privateWindowsLeftOut
        case .everyWindow, .notChosen, nil: return .notChosen
        }
    }

    var privateWindowsLine: String? {
        guard let recordsPrivateWindows else { return nil }
        if recordsPrivateWindows { return "Private windows included, with their text" }
        return videoShowsEveryWindow
            ? "Private windows included" : "Private windows left out"
    }

    var asksWhatToRecord: Bool {
        recordsPrivateWindows != nil && recordChoice == nil && !savesEveryWindow
            && !isSetupUnfinished && !isAway && !isAsleep
    }
}

enum RecordChoiceWords {
    static let title = "What should Recall record?"
    static let heading = "Good to know before you record private windows too:"
    static let menu = "Choose What to Record…"
    static let unsavedMenu = "Choice Not Saved…"
    static let everyWindow = "Record private windows too"
    static let leaveOut = "Leave private windows out"

    static let everyWindowNote =
        "The video shows your whole screen, except the apps left out below."
    static let leaveOutNote =
        "Recall leaves out the private windows it recognizes. It can miss one. While it checks, pictures of other windows can be missing too."

    static let question = "Record private windows too?"
    static func questionNote(textIsSaved: Bool) -> String {
        questionStart
            + (textIsSaved
                ? " Their text is saved too, as you set in config.json, and AI apps can read it."
                : "")
    }
    private static let questionStart =
        "From now on, the video shows them like other windows, except in Firefox and Tor. Websites you left out will be in the video too while they’re open. This video stays only on this Mac: AI apps get no pictures from it, and it isn’t in the Google Drive backup."
    static let confirm = "Record Them Too"

    static let change =
        "A change counts from now on. What’s saved stays until you delete it or it reaches a time or space limit. Delete Recent in the menu removes everything from up to the last 24 hours, not only private windows."
    static let needsVideo = "Screen video is off. The first choice counts only while it’s on."
    static let unsaved =
        "Private windows are left out, but Recall couldn’t save all of that. It keeps trying. Don’t quit Recall until this is gone."
    static let saveAgain = "Save Again"

    static func points(textIsSaved: Bool) -> [String] {
        [
            textIsSaved
                ? "Private windows are recorded, such as Incognito. Their text is saved too, as you set in config.json, and AI apps can read it."
                : "Private windows are in the video, such as Incognito. Recall leaves out their text, if it recognizes them. Then search doesn’t find them. Replay shows them for an hour. After that, the Timeline shows them only close to saved text or speech.",
            "Passwords and card numbers you can see are in the video, also on password websites and in password extensions.",
            "Notifications can show too, whichever app they’re from.",
            "Other people are in it too, with their messages, names and faces.",
            "Anyone who can use your unlocked Mac can open Recall and see it.",
            "Websites are in the video while they’re open, also your bank and ones you leave out. Recall leaves out their text, if it recognizes them. To keep one out, pause first or leave out the whole browser.",
            "This video stays only on this Mac. AI apps get no pictures from it, not even of ordinary windows. It isn’t in the Google Drive backup. Without a Time Machine backup, it’s gone if you lose this Mac. Pictures of Recall’s own windows, if you record them, are saved as before.",
            "Apps Recall can only read as a picture are saved without their text, so search doesn’t find it.",
            "Apps left out: the ones in Never Recorded, Recall’s own list, the programs Recall sees they started, and Firefox, Tor and other browsers Recall knows are built on Firefox. macOS’s own messages and its password, Touch ID, AutoFill, open and save dialogs are left out too.",
            "Recall can miss a program that belongs to a left-out app. The Dock can show a small picture of a minimized window, also of a left-out app. To be sure, pause first.",
            "This choice doesn’t change sound.",
        ]
    }

    static func status(_ state: RecordChoiceState) -> String? {
        switch state {
        case .everyWindow, .privateWindowsLeftOut: nil
        case .notChosen: "Not chosen yet. Recall leaves private windows out, as before."
        case .asSetInFile:
            "Private windows are recorded, as you set in config.json. The first choice also saves windows Recall can’t check, which can be websites you left out. The second choice makes Recall stricter with sound too: when it can’t check a browser window, sound from other apps can be missing."
        }
    }

    static func lines(for state: MenuState) -> [String] {
        let shown = state.recordChoiceState
        let chosen =
            switch shown.choice {
            case .everyWindow: everyWindow
            case .privateWindowsLeftOut: leaveOut
            case .notChosen, nil: "Not chosen"
            }
        return ["\(title) \(chosen)", everyWindowNote, leaveOutNote]
            + [status(shown)].compactMap { $0 }
            + [heading] + points(textIsSaved: state.recordsPrivateWindows == true)
            + (state.recordChoiceIsUnsaved ? [unsaved, saveAgain] : [])
            + (state.savesVideo ? [] : [needsVideo]) + [change]
    }
}

struct RecordChoiceSettings: View {
    let state: MenuState
    var mark: SettingsMark?
    let handle: (MenuAction) -> Void
    @State private var asking = false

    var body: some View {
        Section {
            Picker(
                RecordChoiceWords.title,
                selection: Binding<RecordChoice?>(
                    get: { state.recordChoiceState.choice },
                    set: { if let choice = $0 { choose(choice) } }
                )
            ) {
                option(RecordChoiceWords.everyWindow, RecordChoiceWords.everyWindowNote)
                    .tag(RecordChoice?.some(.everyWindow))
                option(RecordChoiceWords.leaveOut, RecordChoiceWords.leaveOutNote)
                    .tag(RecordChoice?.some(.privateWindowsLeftOut))
            }
            .modifier(ThemeControl())
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("recall.settings.recordChoice")
            .marked(.privateWindows, mark)
            .confirmationDialog(RecordChoiceWords.question, isPresented: $asking) {
                Button(RecordChoiceWords.confirm) { handle(.record(.everyWindow)) }
            } message: {
                Text(
                    RecordChoiceWords.questionNote(
                        textIsSaved: state.recordsPrivateWindows == true
                    )
                )
            }
            if state.recordChoiceIsUnsaved {
                Text(RecordChoiceWords.unsaved).fixedSize(horizontal: false, vertical: true)
                Button(RecordChoiceWords.saveAgain) { handle(.record(.privateWindowsLeftOut)) }
                    .accessibilityIdentifier("recall.settings.recordChoice.saveAgain")
            }
            if let status = RecordChoiceWords.status(state.recordChoiceState) {
                Text(status).fixedSize(horizontal: false, vertical: true)
            }
            if !state.savesVideo {
                Text(RecordChoiceWords.needsVideo).fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            VStack(alignment: .leading, spacing: PanelMetrics.tight) {
                SettingsNote(RecordChoiceWords.heading)
                ForEach(points, id: \.self) { SettingsNote("• \($0)") }
                SettingsNote(RecordChoiceWords.change)
            }
        }
        .onAppear { if state.recordChoice == nil { handle(.sawRecordChoice) } }
    }

    private var points: [String] {
        RecordChoiceWords.points(textIsSaved: state.recordsPrivateWindows == true)
    }

    private func option(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(note)
                .font(.subheadline)
                .foregroundStyle(.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choose(_ choice: RecordChoice) {
        guard choice != state.recordChoiceState.choice else { return }
        if choice == .everyWindow { asking = true } else { handle(.record(choice)) }
    }
}
