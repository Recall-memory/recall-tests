import Foundation
import RecallKit
import Security

struct PlainProblem: Equatable {
    let what: String
    var help = ""
    var pointsToStatus = false

    var advice: String { help.isEmpty ? what : "\(what) \(help)" }
    var sentence: String { pointsToStatus ? advice + " Check Settings → Status." : advice }

    static let unknown = PlainProblem(what: "something went wrong.", pointsToStatus: true)

    static func known(_ error: String, canRetry: Bool) -> PlainProblem? {
        let retry = canRetry ? ", then choose Retry in the Recall menu." : "."
        func has(_ parts: String...) -> Bool { parts.contains { error.contains($0) } }
        let database = sqlite(error).map { $0 & 0xff }

        if database == 13 || system(error, "NSCocoaErrorDomain", [640])
            || system(error, "NSPOSIXErrorDomain", [28, 69])
            || has("No space left on device", "Disc quota exceeded")
        {
            return PlainProblem(
                what: "your disk is full.",
                help: canRetry
                    ? "Free up space on this disk" + retry
                    : "Free up space on this disk to keep recording."
            )
        }
        if has("lost its history", "The database was moved or replaced") {
            return PlainProblem(
                what: "it couldn’t find your original history.",
                help: (canRetry ? "Don’t choose Retry yet. First check" : "Check")
                    + " that your original recall.db is in Recall’s data folder."
            )
        }
        if error.hasPrefix(ConfigFileError.lost) {
            return PlainProblem(
                what: "its settings file, config.json, is missing.",
                help: "Put it back in Recall’s data folder, then quit Recall and open it again. "
                    + "Or choose Settings Missing… in the Recall menu."
            )
        }
        if error.hasPrefix("Cannot use "), has("config.json") {
            return PlainProblem(
                what: "there is a problem in config.json.",
                help: "Don’t delete it, because it holds your hidden apps and other privacy "
                    + "settings. Fix it" + retry,
                pointsToStatus: true
            )
        }
        if has("made by a newer Recall") {
            return PlainProblem(what: "a newer Recall saved this history.", help: "Update Recall.")
        }
        if has(
            "does not open this database",
            "the Keychain has no \"Recall",
            "The database key is ",
            "in the Keychain but could not read it back"
        ) {
            return PlainProblem(
                what: "it couldn’t find the right key for your history in Keychain.",
                help: "Don’t delete anything.",
                pointsToStatus: true
            )
        }
        if has("did not accept the 32-byte database key") {
            return PlainProblem(
                what: "it couldn’t open your history.",
                help: "Don’t delete anything.",
                pointsToStatus: true
            )
        }
        if isKeyDenied(error) {
            return PlainProblem(
                what: "it needs its key in Keychain to open your history. Nothing was deleted.",
                help: (canRetry ? "Choose Retry in the Recall menu. " : "Open Recall again. ")
                    + "When macOS asks, type your Mac’s login password and choose Always Allow "
                    + "if it’s offered."
            )
        }
        if has("Keychain error ") {
            return PlainProblem(
                what: "macOS didn’t let it use its key in Keychain.",
                help: "Unlock your Mac and allow Recall if macOS asks" + retry
            )
        }
        if database == 5
            || has("another Recall process still", "another process still has it open")
        {
            return PlainProblem(
                what: "another copy of Recall or a connected app is using your history.",
                help: "If macOS asks about a key in Keychain, answer it. Otherwise quit the other "
                    + "one" + retry
            )
        }
        if database == 3 || database == 14
            || database == 8 && !has("SQLite error \(movedDatabase):")
            || system(error, "NSCocoaErrorDomain", [257, 513, 642])
            || system(error, "NSPOSIXErrorDomain", [1, 13, 30])
            || has("Permission denied", "Operation not permitted", "Read-only file system")
        {
            return PlainProblem(
                what: "macOS didn’t let it use a file it needs.",
                help: "Check that you can open Recall’s data folder and that recall.db is "
                    + "still in it" + retry
            )
        }
        if has("needs to upgrade its database and copies it") {
            return PlainProblem(
                what: "it couldn’t copy your history before an upgrade. Nothing was changed.",
                help: "Check that this disk has enough free space" + retry
            )
        }
        if database == 10 {
            return PlainProblem(
                what: "it couldn’t read or save your history on this disk.",
                help: "Check that the disk is connected and recall.db is still in Recall’s "
                    + "data folder" + retry
            )
        }
        if database == 11 || database == 26 || has("A saved moment could not be read back") {
            return PlainProblem(
                what: "it couldn’t read your saved history.",
                help: "Don’t delete anything.",
                pointsToStatus: true
            )
        }
        return nil
    }

    private static let movedDatabase = 1032

    static func isKeyDenied(_ error: String) -> Bool {
        error == "Keychain error \(errSecUserCanceled)."
            || error == "Keychain error \(errSecAuthFailed)."
    }

    private static func sqlite(_ error: String) -> Int32? {
        error.firstMatch(of: /SQLite error (\d+)/).flatMap { Int32($0.1) }
    }

    private static func system(_ error: String, _ domain: String, _ codes: Set<Int>) -> Bool {
        error.matches(of: /Domain=(\w+) Code=(\d+)/).contains {
            $0.1 == domain && Int($0.2).map(codes.contains) == true
        }
    }
}

extension MenuState {
    func plainError(_ error: String) -> String {
        guard !isPlain(error) else { return error }
        return (PlainProblem.known(error, canRetry: canRetryStartup) ?? .unknown).sentence
    }

    func detailedError(_ error: String) -> String {
        guard !isPlain(error),
            let problem = PlainProblem.known(error, canRetry: canRetryStartup)
        else { return error }
        return "\(problem.advice) Details: \(error)"
    }

    var keyDeniedAdvice: String? {
        guard let openFailure, isKeyDenied,
            let problem = PlainProblem.known(openFailure, canRetry: canRetryStartup)
        else { return nil }
        return "Recall stopped: \(problem.sentence) If you moved to a new Mac, check that your "
            + "old data folder is in place first."
    }

    var isKeyDenied: Bool { openFailure.map(PlainProblem.isKeyDenied) == true }

    private func isPlain(_ error: String) -> Bool {
        quitCleanupPending || databaseLost || initialPauseUnconfirmed
            || error == Self.databaseChanged || isSavingStopped
    }
}
