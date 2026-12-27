import AppKit
import os

nonisolated enum CallApp {
    private static let logger = Logger(subsystem: "io.github.harsha0912.recall", category: "audio")

    static func ask(_ pid: Int32) -> NSRunningApplication? {
        NSRunningApplication(processIdentifier: pid)
    }

    static func running(
        _ pid: Int32,
        ask: (Int32) -> NSRunningApplication? = CallApp.ask
    ) -> NSRunningApplication? {
        find(pid, ask: ask, log: note)
    }

    static func note(_ line: String) {
        logger.log("call app: \(line, privacy: .public)")
    }

    static func find<App>(
        _ pid: Int32,
        ask: (Int32) -> App?,
        process: (Int32) -> ZoomCall.Program? = ZoomCall.program,
        wait: () -> Void = { usleep(3_000) },
        log: (String) -> Void
    ) -> App? {
        if let app = ask(pid) { return app }
        return findAgain(pid, ask: ask, process: process, wait: wait, log: log)
    }

    static func findAgain<App>(
        _ pid: Int32,
        ask: (Int32) -> App?,
        process: (Int32) -> ZoomCall.Program?,
        wait: () -> Void,
        log: (String) -> Void
    ) -> App? {
        let program = process(pid)
        for _ in 1...5 where program != nil {
            wait()
            let app = ask(pid)
            guard process(pid) == program else { break }
            guard let app else { continue }
            log("macOS had no answer for a moment, asked again")
            return app
        }
        let isThere = program != nil && process(pid) == program
        log(isThere ? "macOS has no answer" : "its process is gone or changed")
        return nil
    }
}
