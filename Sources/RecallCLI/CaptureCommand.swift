import ArgumentParser
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct CaptureCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "capture",
        abstract: "Save what is on screen now, once or on a timer."
    )

    @OptionGroup var data: DataOptions

    @Flag(help: "Capture one moment and exit.")
    var once = false

    @Option(help: "Capture every this many seconds until you press Control-C.")
    var interval: Double?

    func validate() throws {
        if once == (interval != nil) {
            throw ValidationError("Pass either --once or --interval <seconds>.")
        }
        if let interval, !CaptureInterval.isValid(interval) {
            let minimum = UserSettings.minimumCaptureInterval
            throw ValidationError("--interval must be a number of seconds, at least \(minimum).")
        }
    }

    func run() throws {
        guard AccessibilityReader.isTrusted else {
            print(PermissionSteps.text)
            throw ExitCode.failure
        }
        let directory = data.directory
        let keyStore = KeychainKeyStore()
        let context = try CaptureContext.forCommand(
            in: directory,
            mediaFiles: LazyMediaFiles(dataDirectory: directory, keyStore: keyStore)
        ) {
            try RecallDatabase.open(in: directory, keyStore: keyStore)
        }
        let pipeline = try CapturePipeline.live(
            config: context.config,
            exclusions: context.exclusions,
            store: context.database.moments
        )
        let settings = CommandSettings(directory: directory, list: context.exclusions)
        let switches = CommandSwitches(control: RecordingControl(dataDirectory: directory))
        pipeline.follow(switches, settings: settings)

        guard let interval else {
            if let stop = switches.screenStop { throw NothingRecorded(stop: stop) }
            print(try pipeline.captureOnce(with: settings).logLine)
            return
        }
        print("Capturing every \(interval) s into \(directory.path). Control-C stops.")
        var said: CommandSwitches.Stop?
        while true {
            do {
                let stop = switches.screenStop
                let outcome = try pipeline.captureOnce(with: settings)
                if let stop {
                    if stop != said { print(StopWords.waiting(stop)) }
                } else {
                    print(outcome.logLine)
                }
                said = stop
            } catch {
                FileHandle.standardError.write(Data("capture failed: \(error)\n".utf8))
            }
            fflush(stdout)
            RunLoop.main.run(until: Date().addingTimeInterval(interval))
        }
    }
}
