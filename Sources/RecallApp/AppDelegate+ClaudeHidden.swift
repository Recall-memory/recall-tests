import AppKit
import RecallCore
import RecallKit

extension AppDelegate {
    func setAppHide(
        _ app: FrontApp,
        duration: AppHideDuration?,
        replacing approved: ActiveAppHide? = nil,
        lookup: Result<LatestRecord, any Error>? = nil
    ) {
        guard !awayGate.isAway, !controller.state.isAway, !controller.state.isAsleep else { return }
        func present(_ question: () -> Void) {
            guard lookup != nil else { return AskedWindow.asking(question) }
            NSApp.activate()
            question()
        }
        let alert = NSAlert()
        do {
            let kept = try ConfigFile.setAppHide(
                app.bundleID,
                duration: duration,
                dataDirectory: dataDirectory,
                latest: try? lookup?.get(),
                replacing: approved
            )
            statusWriter.write(controller.state, evenIfUnchanged: true)
            if let settings = searchPanel.model?.settings, settings.section == .hiddenApps {
                settings.refresh()
            }
            alert.messageText = kept.map(app.keptNotice) ?? app.hideNotice(duration)
            alert.informativeText =
                (kept == nil ? "" : FrontApp.keptReason) + FrontApp.sharingScope
        } catch let change as ConfigFile.ReducedProtection {
            alert.alertStyle = .warning
            alert.messageText = "Reduce protection for \(app.name)?"
            alert.informativeText =
                change.rule.until == nil
                ? "This changes Always. AI apps could see earlier screen history for \(app.name). Screen data from timed filters stays hidden."
                : "The current filter ends sooner. AI apps could see new screen data after it ends. Earlier protected screen data stays hidden."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: duration == nil ? "Remove Filter" : "Change Duration")
            present {
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                setAppHide(app, duration: duration, replacing: change.rule)
            }
            return
        } catch is ConfigFile.HistoryNotChecked where lookup == nil {
            checkHistory(hiding: app) { [weak self] lookup in
                self?.setAppHide(app, duration: duration, replacing: approved, lookup: lookup)
            }
            return
        } catch let unchecked as ConfigFile.HistoryNotChecked {
            alert.alertStyle = .warning
            alert.messageText = "The filter for \(app.name) is still on"
            alert.informativeText = "\(unchecked)"
        } catch {
            logger.error("Could not save the screen sharing filter")
            present {
                ProblemAlert.show(
                    "Recall could not save that change",
                    message: ProblemAlert.advice(for: error),
                    details: "\(error)"
                )
            }
            return
        }
        alert.addButton(withTitle: "OK")
        present { alert.runModal() }
    }

    private func checkHistory(
        hiding app: FrontApp,
        then finish: @escaping @MainActor @Sendable (Result<LatestRecord, any Error>) -> Void
    ) {
        Task {
            let lookup: Result<LatestRecord, any Error>
            do {
                lookup = .success(try await latestRecord(hiding: app))
            } catch {
                logger.error("Could not check the history before changing a screen sharing filter")
                lookup = .failure(error)
            }
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { finish(lookup) }
            }
        }
    }

    private func latestRecord(hiding app: FrontApp) async throws -> LatestRecord {
        try appHideClock.check(dataDirectory: dataDirectory)
        let filter = try ConfigFile.load(dataDirectory: dataDirectory).claudeHidden
        let now = Date()
        let end = filter.timerEnd(of: app.bundleID, now: now) ?? now
        guard let database = context?.database else { throw ConfigFile.HistoryNotChecked() }
        let saved = try await Task.detached {
            try database.latestScreenTime(before: end)
        }.value
        try appHideClock.check(dataDirectory: dataDirectory)
        return appHideClock.latestRecord(before: end, saved: saved)
    }
}

extension AppHideDuration {
    var menuTitle: String {
        switch self {
        case .fifteenMinutes: "For 15 Minutes"
        case .oneHour: "For 1 Hour"
        case .untilTomorrow: "Until Tomorrow"
        case .always: "Always"
        }
    }

    static let groups: [(title: String, choices: [AppHideDuration])] = [
        ("New screens", [.fifteenMinutes, .oneHour, .untilTomorrow]),
        ("Old and new screens", [.always]),
    ]
}

extension FrontApp {
    static let sharingScope =
        "Claude and other Recall MCP clients, recall context, recall search and the full-token API respect these screen filters. "
        + "Changes apply on the next request or context copy. Screen recording, audio transcripts and local search stay available.\n\n"
        + "Timed filters protect screen data recorded during the hidden interval, and in the 3 seconds before it, forever, even after removal. With a timed filter, AI apps can often still find what was saved before it, such as a page that was already open. They may also find words from around its start or end, or a page Recall saves again afterwards. Until Tomorrow ends at local midnight. Always hides past and future screen data while active. Changing or removing Always can reveal earlier history."

    static let keptReason =
        "The Mac's clock moved back, so Recall has already recorded screen data with later times "
        + "than now. The filter stays on until then, so that nothing it may have covered is shared.\n\n"

    func keptNotice(until end: Date) -> String {
        "Still hiding screen data for \(name) from AI until "
            + end.formatted(date: .abbreviated, time: .standard)
    }

    static let hiddenAppsNote =
        "Always hides old and new screens from AI apps. A set time hides screens recorded during that time or in the 3 seconds before, and those stay hidden for good. If an app is very slow, AI apps may still find words that were on screen as you chose. They may also find words from the end of that time, usually the last few seconds, if Recall reads them from a picture. AI apps can often still find what was saved before the hide, such as a page that was already open. If a page changes around that time, what it showed earlier can be hidden too. While a page stays open after the time ends, its later text can stay hidden for good too. Recall can save the same text again, for example when the page changes, you come back to it or Recall restarts. AI apps can then find it. Changes apply on the next request or context copy. That includes recall search, recall context and the full-token API.\n\n"
        + "Recall still records these screens. Quick Search still finds them, and AI apps can still read all audio transcripts. Until Tomorrow ends at midnight. If you shorten or remove Always, AI apps can see older screens again."

    func hideNotice(_ duration: AppHideDuration?) -> String {
        switch duration {
        case .fifteenMinutes: "Hiding screen data for \(name) from AI for 15 minutes"
        case .oneHour: "Hiding screen data for \(name) from AI for 1 hour"
        case .untilTomorrow: "Hiding screen data for \(name) from AI until local midnight"
        case .always: "Hiding screen data for \(name) from AI until removed"
        case nil: "Removed the active filter for \(name)"
        }
    }

    @MainActor var compactHideTitle: String {
        let singleLine = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var short = String(singleLine.prefix(24))
        let font = NSFont.menuFont(ofSize: 0)
        while !short.isEmpty {
            let title = "Hide \(short)\(short == singleLine ? "" : "…") from AI"
            if (title as NSString).size(withAttributes: [.font: font]).width <= 158 { return title }
            short.removeLast()
        }
        return "Hide App from AI"
    }
}
