import RecallKit
import SwiftUI

struct DateJumpNote: View {
    static let title = "Is this Mac’s date right?"
    static let confirm = "Date Is Right, Delete Old Recordings"
    static let confirmWhileHeld = "Date Is Right"
    static let keep = "Keep Everything for Now"

    let jump: DateJump
    let isKept: Bool
    var isHeld = false
    let measure: (@Sendable () async throws -> OldRecordings)?
    let handle: (MenuAction) -> Void
    @State private var old: OldRecordings?
    @State private var couldNotCount = false

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(Self.title).fontWeight(.semibold)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(
                        ThemeInk(role: .warning)
                    )
                }
                Text(Self.reason(jump, today: Date()))
                Text(Self.choice(old, isHeld: isHeld, couldNotCount: couldNotCount))
                Text(Self.wrong)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(isHeld ? Self.confirmWhileHeld : Self.confirm) {
                    handle(.confirmDate(jump))
                }
                .disabled(!Self.mayConfirm(old, isHeld: isHeld, couldNotCount: couldNotCount))
                if !isKept {
                    Button(Self.keep) { handle(.keepOldRecordings(jump)) }
                }
            }
        }
        .task(id: jump, priority: .utility) {
            old = nil
            couldNotCount = false
            let found = try? await measure?()
            guard !Task.isCancelled else { return }
            old = found
            couldNotCount = found == nil
        }
    }

    static func reason(
        _ jump: DateJump,
        today: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let style = Date.FormatStyle(
            date: .long,
            time: .omitted,
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        guard !jump.isRestored else {
            return "It says \(today.formatted(style)). Your history was restored, and its newest "
                + "recording is about \(jump.days) days old. So Recall hasn’t deleted any old "
                + "recordings yet."
        }
        return "It says \(today.formatted(style)). That’s \(jump.days) days later than Recall "
            + "expected, so Recall has stopped deleting old recordings. That’s normal if this "
            + "Mac was switched off for that long."
    }

    static func mayConfirm(_ old: OldRecordings?, isHeld: Bool, couldNotCount: Bool) -> Bool {
        isHeld || old != nil || couldNotCount
    }

    static func choice(
        _ old: OldRecordings?,
        isHeld: Bool = false,
        couldNotCount: Bool = false,
        locale: Locale = .current
    ) -> String {
        guard !isHeld else {
            return "If the date is right, Recall still deletes nothing until you turn off "
                + "keeping old video and audio on Google Drive."
        }
        guard let old else {
            return couldNotCount
                ? "If the date is right, Recall can delete what’s past your limits. It couldn’t count "
                    + "that now. Some of it may be only in your Google Drive backup, and deleting "
                    + "that is final."
                : "Recall is counting what’s past your limits."
        }
        let sentence = old.sentence(movesToDrive: false, locale: locale)
        let final: String =
            switch old.onlyInBackup {
            case ...0: ""
            case 1:
                " 1 of these recordings is only in your Google Drive backup. Deleting it is final: "
                    + "this Mac can’t get it back."
            default:
                " \(old.onlyInBackup.formatted(.number.locale(locale))) of these recordings are only "
                    + "in your Google Drive backup. Deleting them is final: this Mac can’t get them "
                    + "back."
            }
        return "If the date is right, \(sentence).\(final)"
    }

    static let wrong =
        "If it’s wrong, correct it in System Settings. Recall then carries on by itself."
}
