import Foundation
import RecallKit

enum AppStatusLines {
    static func lines(in directory: URL, configuredPrivateWindows: Bool? = nil) -> [String] {
        let status: AppStatus?
        do {
            status = try AppStatusFile.read(in: directory)
        } catch {
            return ["Recall app:    cannot read \(AppStatusFile.fileName): \(error)"]
        }
        guard let status else {
            return ["Recall app:    no status yet (the app has not run with this data folder)"]
        }
        if status.isStale() {
            if status.isOpenButSilent() {
                return [
                    "Recall app:    open but not answering (last seen \(ago(status.writtenAt))), "
                        + "so recent work may be missing"
                ]
            }
            let word = AppStatus.processIsRunning(status.pid) ? "not reporting" : "not running"
            return ["Recall app:    \(word) (last seen \(ago(status.writtenAt)))"]
        }
        var parts = [status.state.rawValue, "pid \(status.pid)"]
        if status.version.utf8.count <= 64,
            status.version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil
        {
            parts.append("version \(status.version)\(status.buildStamp?.suffix ?? "")")
        }
        parts.append("reported \(ago(status.writtenAt))")
        if let last = status.lastCaptureAt,
            status.writtenAt.timeIntervalSince(last) > AppStatus.heartbeat
        {
            parts.append("no capture since \(ago(last))")
        }
        if let until = status.pausedUntil {
            parts.append("until \(until.formatted(date: .omitted, time: .shortened))")
        }
        if let message = status.message {
            parts.append(message)
        }
        var lines = ["Recall app:    " + parts.joined(separator: ", ")]
        if status.menuBarItemShown == false {
            lines.append("  " + MenuBarHint.statusLine)
        }
        if status.holdsUnsavedChoice == true {
            lines.append("  " + PrivateWindowsLine.unsaved)
        } else if let line = PrivateWindowsLine.mismatch(
            configured: configuredPrivateWindows,
            running: status.recordsPrivateWindows
        ) {
            lines.append("  " + line)
        }
        lines.append("  Permissions: " + permissions(of: status))
        for source in status.sources ?? [] {
            lines.append("  \(source)")
        }
        if let hotKeys = status.hotKeys, !hotKeys.isEmpty {
            lines.append("  Hot keys: " + hotKeys.joined(separator: ", "))
        }
        if let retention = status.retention {
            lines.append("  Retention: " + retention)
        }
        lines += lifecycleLines(of: status)
        return lines
    }

    static func lifecycleLines(of status: AppStatus) -> [String] {
        var lines: [String] = []
        if let lifecycle = status.lifecycle {
            if let transition = lifecycle.transitionLine {
                let when = lifecycle.at.map {
                    " at \($0.formatted(date: .omitted, time: .standard))"
                }
                lines.append("  Last transition: \(transition)\(when ?? "")")
            }
            lines.append("  Subsystems: \(lifecycle.subsystemLine)")
            if !lifecycle.away.isEmpty {
                lines.append("  Away: \(lifecycle.away.joined(separator: ", "))")
            }
            if let stillStopping = lifecycle.stillStopping, !stillStopping.isEmpty {
                lines.append(
                    "  Still stopping: \(stillStopping.joined(separator: ", ")) "
                        + "(no answer within \(Int(LiveSources.stopTimeout)) s)"
                )
            }
            if let lockCheck = lifecycle.lockCheck {
                lines.append("  Lock check: \(lockCheck)")
            }
            if let power = lifecycle.power {
                lines.append("  Power: \(power)")
            }
            if let note = lifecycle.note {
                lines.append("  Note: \(note)")
            }
        }
        if let loginItem = status.loginItem {
            let path = status.appPath.map { ", app at \($0)" } ?? ", not running from an app bundle"
            lines.append("  Start at login: \(loginItem.rawValue)\(path)")
        }
        return lines
    }

    private static func permissions(of status: AppStatus) -> String {
        let accessibility = status.accessibilityTrusted ? "yes" : "no"
        let screen = status.screenRecording?.rawValue ?? "unknown"
        let microphone = status.microphone?.rawValue ?? "unknown"
        return
            "Accessibility \(accessibility), Screen Recording \(screen), Microphone \(microphone)"
    }

    private static func ago(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        return seconds < 120 ? "\(seconds) s ago" : "\(seconds / 60) min ago"
    }
}
