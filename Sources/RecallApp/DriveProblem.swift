import Foundation
import RecallDrive
import RecallKit
import RecallStorage

struct DriveProblem: Equatable {
    let note: String
    let details: String
    var asksToSignIn = false

    static let setting = "“\(SettingsItem.googleDrive.title)”"

    init(signingIn error: any Error) {
        note = "Recall couldn’t finish signing in to Google Drive. " + Self.advice(for: error)
        details = "\(error)"
    }

    init(turningOff error: any Error, step: TurnOffStep, isOn: Bool, signsOutLater: Bool = false) {
        details = "\(error)"
        guard step != .signingOut else {
            self.note =
                "\(Self.setting) is off, but Recall couldn’t remove its Google sign-in from this Mac. "
                + (signsOutLater
                    ? "Recall tries again the next time it opens your history."
                    : "The sign-in may still be in this Mac’s Keychain.")
            return
        }
        var note =
            isOn
            ? "Recall couldn’t turn off \(Self.setting), so it’s still on."
            : "Recall couldn’t finish turning off \(Self.setting)."
        if step == .deletingCopies {
            note += " Some or all copies on Google Drive may already be deleted."
        }
        if case DriveError.signedOut = error {
            note += " Sign in to Google Drive again, then turn it off."
            asksToSignIn = true
        } else {
            note += " " + Self.advice(for: error)
        }
        self.note = note
    }

    enum TurnOffStep: Equatable {
        case starting, deletingCopies, signingOut
    }

    static func advice(for error: any Error) -> String {
        switch error {
        case SignInError.refused("access_denied"):
            "Google says access wasn’t allowed. Sign in again and allow it when Google asks."
        case SignInError.stateMismatch:
            "The answer didn’t belong to this sign-in. Try again, using only the page Recall opens."
        case SignInError.refused, DriveError.signedOut:
            "Google didn’t accept the sign-in. Sign in again."
        case SignInError.noRefreshToken:
            "Google didn’t let Recall stay signed in. Sign in again."
        case DriveError.accountChanged:
            "The Google sign-in changed meanwhile, so Recall stopped. Try again."
        case DriveError.http(let status) where status == 429 || status >= 500:
            "Google Drive has a problem right now. Try again later."
        case DriveError.http:
            "Google Drive didn’t accept the request. Try again later."
        case DriveError.incompleteListing:
            "Google Drive didn’t send its whole list of files. Try again later."
        case let error as ConfigFileError where error.isLost: LostSettings.advice
        case let error as ConfigFileError where error.isMissing:
            "config.json is missing from Recall’s data folder, but Recall still uses time or space limits from it. Put the file back, then try again."
        case StorageError.keychain, StorageError.keyNotSaved:
            "Recall couldn’t use its Google sign-in in this Mac’s Keychain. Try again, and unlock the Keychain if macOS asks."
        case _ where isOffline(error):
            "Recall couldn’t reach Google. Check your internet connection, then try again."
        default: ProblemAlert.advice(for: error)
        }
    }

    static func isOffline(_ error: any Error) -> Bool {
        (error as? URLError).map { offline.contains($0.code) } ?? false
    }

    private static let offline: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .timedOut, .internationalRoamingOff, .dataNotAllowed,
    ]
}
