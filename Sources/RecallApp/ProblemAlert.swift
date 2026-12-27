import AppKit
import RecallCore
import RecallKit
import RecallServer
import RecallStorage

@MainActor
enum ProblemAlert {
    static func make(_ title: String, message: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy Details")
        return alert
    }

    static func show(
        _ title: String,
        message: String,
        details: String,
        pasteboard: NSPasteboard = .general,
        run: @MainActor (NSAlert) -> NSApplication.ModalResponse = {
            NSApp.activate()
            return $0.runModal()
        }
    ) {
        let alert = make(title, message: message)
        guard run(alert) == .alertSecondButtonReturn else { return }
        copy(title, message: message, details: details, to: pasteboard)
    }

    static func copy(
        _ title: String,
        message: String,
        details: String,
        to pasteboard: NSPasteboard
    ) {
        copy([title, message, details].joined(separator: "\n\n"), to: pasteboard)
    }

    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    nonisolated static func advice(for error: any Error) -> String {
        switch error {
        case let error as UserSettingsError:
            return settingsAdvice(error.description)
        case let error as ConfigFileError where error.isLost:
            return LostSettings.advice
        case let error as ConfigFileError where error.isSettingsProblem:
            return settingsAdvice(error.reason)
        case is ConfigFileError, ConfigFile.BrowserAudio.Failure.unsafeFile:
            return
                "Recall couldn’t open config.json in its data folder. Check that it’s an ordinary file and that you can open it, then try again. "
                + keepSettings
        case let error as RecordingControlError where error.isUnsavedChange:
            return "Recall couldn’t save that change. " + tryAgain
        case is RecordingControlError:
            return
                "Recall couldn’t read control.json in its data folder, so it stays paused until that’s fixed. "
                + "Quit Recall from its menu. Make sure the file is an ordinary file you can open, "
                + "holding only {\"paused\": true}. "
                + "Then open Recall again and choose your switches before you resume. "
                + "Don’t delete it, because it holds your recording switches."
        case let error as ServerStartError where error.portInUse:
            return error.description
        case let error as StorageError where error.isDiskFull:
            return outOfSpace
        case StorageError.keyLockFailed(_, EACCES), StorageError.keyLockFailed(_, EPERM):
            return notAllowed
        case StorageError.keyLockFailed(_, ENOSPC):
            return outOfSpace
        default: break
        }
        let system = error as NSError
        let code = (system.domain, system.code)
        if code == (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError)
            || code == (NSPOSIXErrorDomain, Int(ENOSPC))
        {
            return outOfSpace
        }
        if code == (NSCocoaErrorDomain, NSFileWriteNoPermissionError)
            || code == (NSCocoaErrorDomain, NSFileReadNoPermissionError)
            || code == (NSPOSIXErrorDomain, Int(EACCES)) || code == (NSPOSIXErrorDomain, Int(EPERM))
        {
            return notAllowed
        }
        return tryAgain
    }

    nonisolated private static let tryAgain =
        "Try again. If it keeps happening, look at the Recall menu. "
        + "Unless it says “Pause Not Saved”, “Choice Not Saved…”, “Settings Missing…” or “Settings File Missing…”, quit "
        + "Recall and open it again."

    nonisolated private static let outOfSpace =
        "This Mac is out of storage space. Free some up, then try again."
    nonisolated private static let notAllowed =
        "macOS didn’t let Recall use a file it needs. Check the permissions on Recall’s data folder, then try again."

    nonisolated private static func settingsAdvice(_ reason: String) -> String {
        "There is a problem in config.json. \(reason) Fix that file in Recall’s data folder, then try again. "
            + keepSettings
    }

    nonisolated private static let keepSettings =
        "Don’t delete it, because it holds your hidden apps and other privacy settings."
}
