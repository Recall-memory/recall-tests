import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallCLI

@Test func theConfigPathWarnsOnlyWhileAFileThatWasThereIsMissing() throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-config-path-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = ConfigFile.url(in: folder)
    #expect(ConfigCommand.PathCommand.warning(in: folder) == nil)

    try Data("{}".utf8).write(to: file)
    try SettingsFileMark.keep(in: folder)
    #expect(ConfigCommand.PathCommand.warning(in: folder) == nil)

    try FileManager.default.removeItem(at: file)
    let warning = try #require(ConfigCommand.PathCommand.warning(in: folder))
    #expect(warning.contains("Don't create or change the file."))

    try Data("{}".utf8).write(to: file)
    #expect(ConfigCommand.PathCommand.warning(in: folder) == nil)
}
