import Foundation
import RecallCore
import Testing

@testable import RecallCLI

private let multilingualConfig = RecallConfig(
    transcriptionTier: .heavy,
    audio: AudioSettings(multilingual: true)
)

@Test func pendingUsesConfigWhenNoFlagIsGiven() throws {
    let command = try TranscribeCommand.parse(["--pending"])

    let speech = command.speechChoice(config: multilingualConfig)

    #expect(speech.tier == .heavy)
    #expect(speech.multilingual)
}

@Test func aFlagOnTheCommandLineWinsOverConfig() throws {
    let command = try TranscribeCommand.parse(["--pending", "--tier", "light", "--no-multilingual"])

    let speech = command.speechChoice(config: multilingualConfig)

    #expect(speech.tier == .light)
    #expect(!speech.multilingual)
}

@Test func withoutAConfigFileTheDefaultsApply() throws {
    let command = try TranscribeCommand.parse(["--pending"])

    let speech = command.speechChoice(config: RecallConfig())

    #expect(speech.tier == .auto)
    #expect(!speech.multilingual)
}

@Test(arguments: [true, false])
func theSavedLineStaysOutOfTheJSON(json: Bool) throws {
    let flags = ["meeting.m4a", "--save"] + (json ? ["--json"] : [])
    let command = try TranscribeCommand.parse(flags)
    var output: [String] = []
    var notes: [String] = []

    try command.show(
        [],
        fileStart: Date(timeIntervalSince1970: 1_800_000_000),
        output: { output.append($0) },
        note: { notes.append($0) }
    )

    let saved = "Saved 0 segments."
    #expect(notes == (json ? [saved] : []))
    #expect(output.count == (json ? 1 : 2))
    #expect(output.contains(saved) == !json)
    if json {
        _ = try JSONSerialization.jsonObject(with: Data(output.joined(separator: "\n").utf8))
    }
}

private func preparationLog(interactive: Bool) throws -> String {
    let pipe = Pipe()
    let printer = DownloadProgressPrinter(
        output: pipe.fileHandleForWriting,
        interactive: interactive
    )
    let report = printer.report
    report("Speech", .nan)
    report("Speech", 0.5)
    report("Speech", 0.5)
    report("Speech", 1)
    report("Speech", 0.5)
    report("Speech", 1)
    report("Speakers", 0)
    report("Speakers", 1)
    try pipe.fileHandleForWriting.close()
    let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
    return String(decoding: data, as: UTF8.self)
}

@Test func aCachedModelIsNotReportedAsANetworkTransfer() throws {
    let log = try preparationLog(interactive: false)
    #expect(log == "Preparing Speech…\nPreparing Speakers…\n")
}

@Test func aTerminalShowsEachComponentWithoutDuplicateTicks() throws {
    let log = try preparationLog(interactive: true)
    let part = "\rPreparing Speech component: 50%\rPreparing Speech component: 100%\n"
    let speakers = "\rPreparing Speakers component: 0%\rPreparing Speakers component: 100%\n"
    #expect(log == part + part + speakers)
}
