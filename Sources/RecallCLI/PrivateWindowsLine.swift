import Foundation
import RecallCore
import RecallKit

enum PrivateWindowsLine {
    static func words(_ records: Bool) -> String {
        records ? "recorded" : "left out"
    }

    static func text(configured: Bool) -> String {
        let how =
            configured
            ? "\"recordPrivateWindows\": true in config.json"
            : "the default; set \"recordPrivateWindows\": true in config.json to record them"
        return "Private windows: \(words(configured)) (\(how))"
    }

    static func text(in directory: URL, configured: Bool) -> String {
        let state = try? RecordingControl(dataDirectory: directory).read()
        return text(
            configured: configured,
            choice: RecordChoiceFile.read(in: directory),
            everyWindow: state?.visualTrial.saveEveryWindow == true,
            savesVideo: state?.visualRecordEnabled == true
                && (try? ConfigFile.load(dataDirectory: directory))?.visualRecord.enabled != false
        )
    }

    static func text(
        configured: Bool,
        choice: RecordChoice?,
        everyWindow: Bool,
        savesVideo: Bool = true
    ) -> String {
        let place = "chosen in Recall under Settings > Recording"
        if everyWindow {
            let words =
                configured
                ? "recorded"
                : savesVideo
                    ? "in the video, their text left out" : "left out while screen video is off"
            return "Private windows: \(words) (\(place))"
        }
        if !configured, choice == .privateWindowsLeftOut {
            return "Private windows: left out (\(place))"
        }
        return text(configured: configured)
    }

    static let unsaved =
        "Not saved yet: a choice you made in Recall. Until it is, the settings shown here can be "
        + "wrong. Do not quit Recall. Look at its menu."

    static func mismatch(configured: Bool?, running: Bool?) -> String? {
        guard let configured, let running, configured != running else { return nil }
        return "Private windows: the running app still has them \(words(running)). "
            + "To apply config.json, look at the Recall menu. "
            + "Unless it says Pause Not Saved or Choice Not Saved, quit and reopen Recall."
    }
}
