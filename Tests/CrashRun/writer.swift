import Foundation
import RecallCore
import RecallStorage

enum CrashWriter {
    static func start(_ database: RecallDatabase, in directory: URL) {
        guard ProcessInfo.processInfo.environment["CRASH_WRITER"] == "1" else { return }
        let go = directory.appendingPathComponent("write-now").path
        let written = open(
            directory.appendingPathComponent("written").path,
            O_CREAT | O_TRUNC | O_WRONLY,
            0o600
        )
        Thread.detachNewThread {
            var saved: Int64 = 0
            while access(go, F_OK) != 0 { usleep(5_000) }
            while true {
                let inserted: Void? = try? database.moments.insert(
                    Moment(
                        timestamp: Date(),
                        appName: "Writer",
                        bundleID: "test.example.writer",
                        windowTitle: "writer \(saved)",
                        url: nil,
                        text: "made up \(saved) \(UInt64.random(in: 0...UInt64.max))",
                        source: .accessibility
                    )
                )
                if inserted != nil {
                    saved += 1
                    pwrite(written, &saved, 8, 0)
                }
                usleep(300)
            }
        }
    }
}
