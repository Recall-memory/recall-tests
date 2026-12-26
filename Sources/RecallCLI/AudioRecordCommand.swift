import ArgumentParser
import Foundation
import RecallAudio
import RecallCore
import RecallKeychain
import RecallKit
import RecallScreen
import RecallStorage

struct AudioRecordCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Record audio for a few seconds and list the clips it saved."
    )

    enum StreamChoice: String, ExpressibleByArgument, CaseIterable {
        case mic, system, both

        var streams: Set<AudioStream> {
            switch self {
            case .mic: [.mic]
            case .system: [.system]
            case .both: [.mic, .system]
            }
        }
    }

    @OptionGroup var data: DataOptions

    @Option(help: "How long to record, in seconds (1 to 3600).")
    var seconds: Int

    @Option(help: "mic, system or both.")
    var stream: StreamChoice = .mic

    @Flag(help: "Keep silent audio too, to check a microphone in a quiet room.")
    var keepSilence = false

    func validate() throws {
        guard (1...3600).contains(seconds) else {
            throw ValidationError("--seconds must be between 1 and 3600.")
        }
    }

    func checkRecording(
        environment: [String: String],
        allowed: ([String: String]) -> Bool = VerificationLaunch.allowed(environment:)
    ) throws {
        guard let request = environment[VerificationLaunch.noMic] else { return }
        guard request == "1", stream == .system,
            data.dataDir == nil || data.dataDir == environment[DataDirectory.environmentKey],
            allowed(environment)
        else {
            throw ValidationError(
                "Microphone omission requires a verified isolated launch and --stream system."
            )
        }
    }

    func run() throws {
        try checkRecording(environment: ProcessInfo.processInfo.environment)
        let directory = data.directory
        let keyStore = KeychainKeyStore()
        let context = try CaptureContext.forCommand(
            in: directory,
            mediaFiles: LazyMediaFiles(dataDirectory: directory, keyStore: keyStore)
        ) {
            try RecallDatabase.open(in: directory, keyStore: keyStore)
        }
        let detection = BrowserDetection(config: context.config)
        let switches = CommandSwitches(control: RecordingControl(dataDirectory: directory))
        let streams = stream.streams
        let settings = CommandSettings(directory: directory, list: context.exclusions)
        let sound = LiveSources.soundRules(
            context.exclusions,
            windows: BrowserWindowEvents(
                host: LiveBrowserWatchHost(detection: detection, live: context.exclusions)
            )
        ) { [memory = WindowRecords()] list, _ in
            await SystemAudioPrivacy.silence(
                exclusions: list,
                memory: memory,
                detection: detection
            )
        }
        let recorder = AudioRecorder(
            context: context,
            chunkHandler: ChunkPrinter(),
            options: AudioRecorderOptions(streams: streams, keepsSilence: keepSilence),
            silencedApps: settings.checking(sound.silencedApps),
            windowEvents: sound.events,
            speechCheck: SileroSpeechCheck(),
            isAway: { switches.soundAway || switches.soundPaused },
            audioEpoch: { switches.audioEpoch },
            savedControl: { switches.soundState(callMode: streams.contains(.system)) },
            isPaused: { switches.soundPaused },
            isMicrophoneOff: { switches.microphoneOff }
        )
        let startedAt = Date()
        print("Recording \(stream.rawValue) for \(seconds) seconds…")
        let (stop, status) = try Blocking.run { [seconds] in
            try await switches.record(
                with: recorder,
                streams: streams,
                settings: streams.contains(.system) ? settings : nil,
                for: .seconds(seconds)
            )
        }
        if let stop {
            guard status != nil else { throw NothingRecorded(stop: stop) }
            print(StopWords.early(stop))
        }
        if let status { print("Status before stopping: \(status)") }
        let rows = try context.database.audioSegments.segments(
            from: startedAt.addingTimeInterval(-1),
            to: .distantFuture
        )
        print(rows.isEmpty ? "No clips saved (silence is not kept)." : "Saved clips:")
        for row in rows {
            print(Self.line(for: row))
        }
    }

    static func line(for segment: AudioSegment) -> String {
        let seconds = segment.endedAt.timeIntervalSince(segment.startedAt)
        return [
            "id \(segment.id ?? 0)",
            segment.stream.rawValue,
            String(format: "%.1f s", seconds),
            "\(segment.bytes / 1024) KB",
            ISO8601DateFormatter().string(from: segment.startedAt),
            segment.file,
        ].joined(separator: "  ")
    }
}

private struct ChunkPrinter: AudioChunkHandler {
    func handle(_ chunk: AudioChunk) async throws {
        let seconds = String(format: "%.1f", chunk.duration)
        print("chunk: \(chunk.stream.rawValue), \(seconds) s, segment \(chunk.audioSegmentID ?? 0)")
    }
}
