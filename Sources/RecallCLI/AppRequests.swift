import ArgumentParser
import Foundation
import RecallCore
import RecallKit

enum AppRequests {
    static func runningApp(in directory: URL, now: Date = Date()) -> AppStatus? {
        guard let status = try? AppStatusFile.read(in: directory), !status.isStale(now: now) else {
            return nil
        }
        return status
    }

    static func send(_ kind: AppRequest.Kind, dataDirectory: URL, now: Date = Date()) throws {
        _ = try RecordingControl(dataDirectory: dataDirectory).update {
            $0.request = AppRequest(kind: kind, requestedAt: now)
        }
    }

    static func refusedToQuit(since asked: Date, in directory: URL) -> Bool {
        guard let refused = (try? AppStatusFile.read(in: directory))?.quitRefusedAt else {
            return false
        }
        return refused.timeIntervalSince1970 >= asked.timeIntervalSince1970.rounded(.down)
    }

    static func askToQuit(
        pid: Int32,
        thisCopy: String?,
        build: AppBuildStamp?,
        dataDirectory: URL,
        now: Date = Date()
    ) throws -> Bool {
        guard let app = runningApp(in: dataDirectory, now: now), app.pid == pid,
            let launch = app.launchID, let build, app.buildStamp == build,
            app.version == RecallVersion.current, let thisCopy, let path = app.appPath,
            canonical(path) == canonical(thisCopy)
        else { return false }
        let control = RecordingControl(dataDirectory: dataDirectory)
        guard FileManager.default.fileExists(atPath: control.fileURL.path) else { return false }
        _ = try control.update {
            $0.request = AppRequest(kind: .quit, requestedAt: now, launchID: launch)
        }
        return true
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func setServer(
        enabled: Bool,
        dataDirectory: URL,
        now: Date = Date(),
        appIsRunning: Bool? = nil
    ) throws -> String {
        try ConfigFile.setServerEnabled(enabled, dataDirectory: dataDirectory)
        let word = enabled ? "on" : "off"
        let isRunning = appIsRunning ?? (runningApp(in: dataDirectory, now: now) != nil)
        guard isRunning else {
            return "Local server turned \(word) in config.json. "
                + "Recall.app is not running; it applies the setting when it starts."
        }
        try send(enabled ? .serverOn : .serverOff, dataDirectory: dataDirectory, now: now)
        return "Local server turned \(word). Recall.app is applying it now; "
            + "`recall status` shows the Local server line."
    }
}

struct QuitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quit",
        abstract: "Quit Recall.app and close its AI connections."
    )

    @OptionGroup var data: DataOptions

    @Option(help: "Seconds to wait for the app to finish saving and exit.")
    var wait: Double = 20

    @Flag(help: "Quit only the app and leave AI connections open, like Quit Recall in the menu.")
    var appOnly = false

    @Option(help: .hidden) var appPid: Int32?

    func run() throws {
        if let appPid {
            try askOnly(appPid)
            return
        }
        let sessions = appOnly ? nil : closeSessions()
        defer { if let sessions { report(sessions) } }
        guard let app = AppRequests.runningApp(in: data.directory) else {
            print("Recall.app is not running with this data folder.")
            return
        }
        let asked = Date()
        try AppRequests.send(.quit, dataDirectory: data.directory, now: asked)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if !AppStatus.processIsRunning(app.pid) {
                print("Recall.app (pid \(app.pid)) has quit.")
                return
            }
            if AppRequests.refusedToQuit(since: asked, in: data.directory) {
                print(
                    "Recall.app (pid \(app.pid)) didn't quit, because your meeting notes have edits "
                        + "you haven't copied. Copy or discard them in the Recall window, then run "
                        + "this again."
                )
                throw ExitCode.failure
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        print(
            "Asked Recall.app (pid \(app.pid)) to quit, but it is still running after "
                + "\(Int(wait)) seconds. It may still be saving or deleting and "
                + "quit by itself soon, or a message in Recall may need an answer. "
                + "Run `recall status` to check."
        )
        throw ExitCode.failure
    }

    private func askOnly(_ pid: Int32) throws {
        let asked = try AppRequests.askToQuit(
            pid: pid,
            thisCopy: LoginItemReport.appBundlePath(),
            build: AppBuildStamp(info: Bundle.main.infoDictionary ?? [:]),
            dataDirectory: data.directory
        )
        guard asked else {
            print("Recall.app (pid \(pid)) is not this copy running with this data folder.")
            throw ExitCode.failure
        }
        print("Asked Recall.app (pid \(pid)) to quit.")
    }

    private func closeSessions() -> Int? {
        guard FileManager.default.fileExists(atPath: data.directory.path) else { return nil }
        let open = RecallSessions.live(in: data.directory).count
        do {
            try RecallSessions.requestStop(.quit, hold: SessionStop.quitHold, in: data.directory)
        } catch {
            print("Could not ask AI connections to close (\(error)).")
            return nil
        }
        return open
    }

    private func report(_ before: Int) {
        let drain = RecallSessions.waitForDrain(
            in: data.directory,
            timeout: min(wait, SessionStop.closeLimit)
        )
        if let line = SessionLines.drained(drain, before: before) { print(line) }
    }
}
