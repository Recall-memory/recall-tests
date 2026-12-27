import Foundation
import RecallEmbeddings
import RecallTestSupport

struct FakeWorkerScript {
    static let crashMarker = "CRASH-THE-WORKER"
    static let failMarker = "FAIL-THIS-TEXT"
    static let closeOutputMarker = "CLOSE-WORKER-OUTPUT"
    static let hangMarker = "HANG-THE-WORKER"

    let folder: URL
    let executable: URL
    let launchLog: URL

    init(body: String = Self.standardBody) throws {
        folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        executable = folder.appendingPathComponent("worker.sh")
        launchLog = folder.appendingPathComponent("launches.log")
        let script = "#!/bin/sh\necho launch >> '\(launchLog.path)'\n" + body
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
    }

    static let standardBody = """
        while IFS= read -r line; do
          case "$line" in
            *\(crashMarker)*) kill -KILL $$ ;;
            *\(closeOutputMarker)*) exec 1>&- ;;
            *\(hangMarker)*) continue ;;
            *\(failMarker)*) echo '{"error":"the model refused"}' ;;
            *'"text"'*) echo '{"vector":[0.6,0.8]}' ;;
            *) echo '{"ready":true}' ;;
          esac
        done
        """

    func launch(requestTimeout: Duration = .seconds(20)) -> EmbeddingWorkerLaunch {
        EmbeddingWorkerLaunch(executable: executable, requestTimeout: requestTimeout)
    }

    func engine(requestTimeout: Duration = .seconds(20)) -> WorkerEmbeddingEngine {
        WorkerEmbeddingEngine(
            modelID: "fake-worker",
            dimensions: 2,
            maxCharacters: 200,
            launch: launch(requestTimeout: requestTimeout)
        )
    }

    func launches() -> Int {
        let log = (try? String(contentsOf: launchLog, encoding: .utf8)) ?? ""
        return log.split(separator: "\n").count
    }
}
