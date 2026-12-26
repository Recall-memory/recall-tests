import ArgumentParser
import Foundation
import RecallAudio
import RecallCore
import RecallKeychain
import RecallKit
import RecallStorage

struct TranscribeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcribe",
        abstract: "Turn an audio file, or recorded audio that is still waiting, into text."
    )

    @OptionGroup var data: DataOptions

    @Argument(help: "An audio file AVFoundation can read: WAV, M4A, MP3, CAF, ...")
    var file: String?

    @Flag(help: "Transcribe recorded audio that has no transcript yet.")
    var pending = false

    @Flag(help: "Also save the transcript, so `recall transcript` can find it.")
    var save = false

    @Option(help: "Hardware tier: auto, light or heavy. With --pending, config.json decides.")
    var tier: TranscriptionTier?

    @Flag(
        inversion: .prefixedNo,
        help: ArgumentHelp(
            "Use Parakeet v3: 25 European languages, weaker in English. With --pending, "
                + "config.json decides."
        )
    )
    var multilingual: Bool?

    @Option(
        help: "Split the file every N seconds. A final piece under 0.3 s joins the previous chunk."
    )
    var chunkSeconds: Double?

    @Option(help: "Set the source (mic or system). Both use numbered voices or unknown.")
    var stream: AudioStream = .system

    @Flag(help: "Skip speaker labels.")
    var noSpeakers = false

    @Flag(help: "With --chunk-seconds: keep the live speaker labels, skip the offline pass.")
    var noRelabel = false

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func validate() throws {
        if pending == (file != nil) {
            throw ValidationError("Give an audio file, or --pending, but not both.")
        }
        if let chunkSeconds, chunkSeconds < 1 {
            throw ValidationError("--chunk-seconds must be at least 1.")
        }
    }

    func run() async throws {
        let progress = DownloadProgressPrinter()
        let config = pending ? try ConfigFile.load(dataDirectory: data.directory) : RecallConfig()
        let speech = speechChoice(config: config)
        let engine = SpeechModels.engine(
            for: speech.tier.resolved(for: HardwareTier.current()),
            multilingual: speech.multilingual,
            progress: progress.report
        )
        let wholeFile = !pending && chunkSeconds == nil
        let makeDiarizer: @Sendable () -> (any Diarizer)? = { [noSpeakers] in
            if noSpeakers {
                return nil
            }
            return wholeFile
                ? SpeechModels.offlineDiarizer(progress: progress.report)
                : SpeechModels.liveDiarizer(progress: progress.report)
        }
        let relabel = !noSpeakers && !noRelabel
        let makeStretchDiarizer: @Sendable () -> (any Diarizer)? = {
            relabel ? SpeechModels.offlineDiarizer(progress: progress.report) : nil
        }
        if pending {
            try await transcribePending(engine: engine, makeDiarizer: makeDiarizer)
        } else if let file {
            let transcriber = FileTranscriber(
                engine: engine,
                makeDiarizer: makeDiarizer,
                makeStretchDiarizer: makeStretchDiarizer
            )
            try await transcribe(URL(fileURLWithPath: file), with: transcriber)
        }
    }

    private func transcribe(_ url: URL, with transcriber: FileTranscriber) async throws {
        let samples = try AudioFileReader.samples(from: url)
        let startedAt = Self.recordingStart(of: url)
        let records = try await ModelOutputGuard.run {
            try await transcribeSamples(samples, startedAt: startedAt, with: transcriber)
        }
        try show(records, fileStart: startedAt)
    }

    func show(
        _ records: [TranscriptRecord],
        fileStart: Date,
        output: (String) -> Void = { print($0) },
        note: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) throws {
        if json {
            output(try TranscriptFormatter.json(records))
        } else {
            output(TranscriptFormatter.fileText(records, fileStart: fileStart))
        }
        guard save else { return }
        let saved = "Saved \(records.count) segments."
        if json { note(saved) } else { output(saved) }
    }

    private func transcribeSamples(
        _ samples: [Float],
        startedAt: Date,
        with transcriber: FileTranscriber
    ) async throws -> [TranscriptRecord] {
        let records: [TranscriptRecord]
        if let chunkSeconds {
            let scratch = try ScratchDatabase(saveTo: save ? data.directory : nil)
            defer { scratch.remove() }
            records = try await transcriber.transcribeInChunks(
                samples,
                chunkSeconds: chunkSeconds,
                stream: stream,
                startedAt: startedAt,
                database: scratch.database
            )
        } else {
            records = try await transcriber.transcribeWhole(
                samples,
                stream: stream,
                startedAt: startedAt
            )
            if save {
                try TranscriptSaver(database: try RecallDatabase.open(in: data.directory))
                    .save(
                        records,
                        stream: stream,
                        audioSegment: nil,
                        startedAt: startedAt,
                        endedAt: startedAt
                    )
            }
        }
        return records
    }

    private func transcribePending(
        engine: any TranscriptionEngine,
        makeDiarizer: @escaping @Sendable () -> (any Diarizer)?
    ) async throws {
        guard let database = try RecallDatabase.openExisting(in: data.directory) else {
            print(MissingHistory.line(in: data.directory))
            return
        }
        let pipeline = TranscriptionPipeline(
            engine: engine,
            makeDiarizer: { _ in makeDiarizer() },
            database: database,
            storedAudio: EncryptedAudioReader(
                mediaFiles: LazyMediaFiles(
                    dataDirectory: data.directory,
                    keyStore: KeychainKeyStore()
                )
            )
        )
        try await ModelOutputGuard.run {
            await pipeline.catchUp()
            await pipeline.waitUntilIdle()
        }
        let counts = await pipeline.counts()
        print("Transcribed \(counts.caughtUp) waiting audio segments.")
        if counts.emptyWithSound > 0 {
            print(
                "\(counts.emptyWithSound) had sound but no text, so they are marked done. "
                    + "That is expected for music or noise."
            )
        }
        if let lastError = counts.lastError, counts.failed > 0 {
            print("\(counts.failed) failed. The last error: \(lastError)")
            throw ExitCode.failure
        }
    }

    func speechChoice(config: RecallConfig) -> (tier: TranscriptionTier, multilingual: Bool) {
        (tier ?? config.transcriptionTier, multilingual ?? config.audio.multilingual ?? false)
    }

    private static func recordingStart(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey])
        return values?.creationDate ?? Date()
    }
}

extension TranscriptionTier: ExpressibleByArgument {}
extension AudioStream: ExpressibleByArgument {}
