import AppKit
import RecallKit
import RecallServer
import RecallStorage

extension AppDelegate {
    var localServer: LocalServer? {
        sources?.sources.lazy.compactMap { $0 as? LocalServer }.first
    }

    func openSearchPage() {
        guard !awayGate.isAway, !controller.state.isAway, !controller.state.isAsleep else { return }
        searchPanel.show(search: panelSearch, state: controller.state) { [weak self] context in
            self?.canAccess(context) == true
        }
    }

    func canAccess(_ context: CaptureContext) -> Bool {
        !awayGate.isAway && !controller.state.isAway && !controller.state.isAsleep
            && controller.state.isDatabaseOpen && self.context?.database === context.database
            && self.context?.mediaFiles === context.mediaFiles
    }

    func toggleLocalServer() {
        setLocalServer(enabled: !controller.state.isServerEnabled)
    }

    func setLocalServer(enabled: Bool) {
        do {
            try ConfigFile.setServerEnabled(enabled, dataDirectory: dataDirectory)
        } catch {
            logger.error("server switch: \(String(describing: error), privacy: .public)")
            Self.showServerProblem(ProblemAlert.advice(for: error), details: "\(error)")
            return
        }
        logger.log("server switch: enabled \(enabled)")
        controller.update { $0.isServerEnabled = enabled }
        guard let server = localServer else { return }
        queueLifecycle { [weak self] _ in
            do {
                try await server.setEnabled(enabled)
                await self?.refreshSourceLines()
            } catch {
                var message =
                    "The local server could not start. " + ProblemAlert.advice(for: error)
                var details = "\(error)"
                do {
                    try await server.setEnabled(false)
                } catch {
                    message += "\n\nRecall could not turn the server off again."
                    details += "\n\(error)"
                }
                await self?.serverDidNotStart(message, details: details)
            }
        }
    }

    private func serverDidNotStart(_ message: String, details: String) {
        let text = Self.rollbackServerSetting(in: dataDirectory, message: message)
        logger.error("server start: \(details, privacy: .private)")
        controller.update { $0.isServerEnabled = false }
        refreshSourceLines()
        Self.showServerProblem(text, details: details)
    }

    static func rollbackServerSetting(in directory: URL, message: String) -> String {
        do {
            try ConfigFile.setServerEnabled(false, dataDirectory: directory)
            return message
        } catch let error as ConfigFileError where error.isLost {
            return "\(message)\n\n\(LostSettings.advice)"
        } catch {
            return message + "\n\nRecall could not save the server switch as off. "
                + "It may start on Retry or next launch. Check server.enabled in config.json."
        }
    }

    private static func showServerProblem(_ text: String, details: String) {
        RunLoopCall.soon {
            MainActor.assumeIsolated {
                ProblemAlert.show(
                    "Recall could not change the local server",
                    message: text,
                    details: details
                )
            }
        }
    }
}
