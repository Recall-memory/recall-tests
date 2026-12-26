import Foundation
import RecallCore
import RecallStorage
import Testing

@testable import RecallKit

private let chosen = """
    {"excludedBundleIDs": ["com.example.Diary"], "excludedHosts": ["diary.example"],
     "claudeHiddenBundleIDs": ["com.example.Vault"]}
    """

private struct Mac {
    let folder: URL
    let keyStore = InMemoryKeyStore()
    let database: RecallDatabase
    var file: URL { ConfigFile.url(in: folder) }

    init(settings: String? = chosen) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-lost-settings-\(UUID().uuidString)")
        database = try RecallDatabase.open(in: folder, keyStore: keyStore)
        try database.moments.insert(
            Moment(
                timestamp: Date().addingTimeInterval(-300),
                appName: "Vault",
                bundleID: "com.example.Vault",
                windowTitle: "Vault",
                text: "ledger",
                source: .accessibility
            )
        )
        if let settings { try write(settings) }
    }

    func write(_ settings: String) throws {
        try Data(settings.utf8).write(to: file, options: .atomic)
    }

    func start() throws -> ExclusionList {
        var context = CaptureContext(
            config: try ConfigFile.load(dataDirectory: folder),
            hardware: .heavy,
            database: database,
            mediaFiles: LazyMediaFiles { throw CocoaError(.fileNoSuchFile) }
        )
        try ConfigFile.useSaved(in: &context)
        return context.exclusions.current
    }

    func lose() throws { try FileManager.default.removeItem(at: file) }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func aStartWithoutTheSettingsFileNeverRecordsWhatWasExcluded() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let before = try mac.start()
    #expect(before.bundleIDs.contains("com.example.Diary"))
    #expect(before.hosts.contains("diary.example"))
    try mac.lose()
    let after = try? mac.start()
    #expect(after?.bundleIDs.contains("com.example.Diary") != false)
    #expect(after?.hosts.contains("diary.example") != false)
}

@Test func aiAppsGetNothingHiddenWhileTheSettingsFileIsMissing() throws {
    let mac = try Mac()
    defer { mac.remove() }
    _ = try mac.start()
    func shared() throws -> Int? {
        try RecallDatabase.openForClaude(in: mac.folder, keyStore: mac.keyStore)?
            .moments.search("ledger", limit: 5).count
    }
    #expect(try shared() == 0)
    try mac.lose()
    #expect((try? shared()) ?? 0 == 0)
}

@Test func aStartStopsUntilTheSettingsFileIsBack() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let before = try mac.start()
    try mac.lose()
    for _ in 1...2 {
        let error = #expect(throws: ConfigFileError.self) { try mac.start() }
        #expect(error?.isLost == true && error?.isMissing == true)
    }
    #expect(!ConfigFile.exists(in: mac.folder))
    try mac.write(chosen)
    #expect(try mac.start() == before)
}

@Test func whoeverNeverChangedASettingStartsAsBefore() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    for _ in 1...2 { #expect(try mac.start() == .defaults) }
    #expect(try !names(in: mac.folder).contains(SettingsFileMark.fileName))
    try ConfigFile.setServerEnabled(true, dataDirectory: mac.folder)
    #expect(try ConfigFile.load(dataDirectory: mac.folder).server.isEnabled)
    #expect(try names(in: mac.folder).contains(SettingsFileMark.fileName))
}

private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path)
}

@Test(arguments: 0..<4)
func nothingWritesASmallerFileWhileTheOldOneIsMissing(_ change: Int) throws {
    let mac = try Mac()
    defer { mac.remove() }
    let list = try mac.start()
    try mac.lose()
    #expect(throws: ConfigFileError.self) {
        switch change {
        case 0: try ConfigFile.setServerEnabled(true, dataDirectory: mac.folder)
        case 1:
            try ConfigFile.setAppHide(
                "com.example.Other",
                duration: .always,
                dataDirectory: mac.folder
            )
        case 2:
            _ = try ConfigFile.setExclusion(
                .app("com.example.Other"),
                on: true,
                inUse: list,
                dataDirectory: mac.folder
            )
        default:
            _ = try ConfigFile.setExclusion(
                .app("com.example.Other"),
                on: true,
                inUse: .defaults,
                dataDirectory: mac.folder
            )
        }
    }
    #expect(!ConfigFile.exists(in: mac.folder))
}

@Test func theFirstChangeOfASettingIsMarked() throws {
    for change in 0..<2 {
        let mac = try Mac(settings: nil)
        defer { mac.remove() }
        if change == 0 {
            try ConfigFile.setAppHide(
                "com.example.Vault",
                duration: .always,
                dataDirectory: mac.folder
            )
        } else {
            _ = try ConfigFile.setExclusion(
                .site("diary.example"),
                on: true,
                dataDirectory: mac.folder
            )
        }
        try mac.lose()
        #expect(SettingsFileMark.settingsAreLost(in: mac.folder))
    }
}

@Test func aFileMadeByHandIsMarkedOnceAndALostMarkIsWrittenAgain() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let mark = mac.folder.appendingPathComponent(SettingsFileMark.fileName)
    for _ in 1...2 {
        try SettingsFileMark.keep(in: mac.folder)
        try SettingsFileMark.keep(in: mac.folder)
        #expect(FileManager.default.fileExists(atPath: mark.path))
        try FileManager.default.removeItem(at: mark)
    }
}

@Test func aMarkThatCannotBeReadStillCounts() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let mark = mac.folder.appendingPathComponent(SettingsFileMark.fileName)
    try Data("{".utf8).write(to: mark)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: mark.path)
    _ = try mac.start()
    try mac.lose()
    #expect(throws: ConfigFileError.self) { try mac.start() }
}

@Test func aMarkThatCannotBeWrittenDoesNotStopRecordingWithKnownSettings() throws {
    let mac = try Mac()
    let files = FileManager.default
    let mark = mac.folder.appendingPathComponent(SettingsFileMark.fileName)
    func allow(_ writes: Bool) throws {
        try files.setAttributes(
            [.posixPermissions: writes ? 0o700 : 0o500],
            ofItemAtPath: mac.folder.path
        )
        try files.setAttributes(
            [.posixPermissions: writes ? 0o600 : 0o400],
            ofItemAtPath: mac.folder.appendingPathComponent(RecallDatabase.fileName).path
        )
    }
    defer {
        try? allow(true)
        mac.remove()
    }
    try allow(false)
    #expect(try mac.start().bundleIDs.contains("com.example.Diary"))
    #expect(!files.fileExists(atPath: mark.path))
    try allow(true)
    try mac.lose()
    #expect(throws: ConfigFileError.self) { try mac.start() }
    try mac.write(chosen)
    _ = try mac.start()
    #expect(files.fileExists(atPath: mark.path))
}

@Test func whatIsHiddenFromAIIsNotLostWithTheFile() throws {
    let mac = try Mac()
    defer { mac.remove() }
    #expect(try ConfigFile.savedFilter(in: mac.folder)?.bundleIDs == ["com.example.Vault"])
    try mac.lose()
    #expect(throws: ConfigFileError.self) { try ConfigFile.savedFilter(in: mac.folder) }
    #expect(try ConfigFile.claudeFilter(in: mac.folder) == nil)
}

@Test func everyCommandThatReadsTheSettingsLeavesTheMark() throws {
    let mac = try Mac()
    defer { mac.remove() }
    _ = try ConfigFile.load(dataDirectory: mac.folder)
    #expect(try names(in: mac.folder).contains(SettingsFileMark.fileName))
}

@Test func theDatabaseRemembersTheSettingsWhenBothFilesAreRemoved() throws {
    let mac = try Mac()
    defer { mac.remove() }
    _ = try mac.start()
    try mac.lose()
    try FileManager.default.removeItem(
        at: mac.folder.appendingPathComponent(SettingsFileMark.fileName)
    )
    #expect(SettingsFileMark.settingsAreLost(in: mac.folder))
    #expect(throws: ConfigFileError.self) { try mac.start() }
}

@Test func startingWithoutTheFileIsPossibleAndNeverReplacesOneThatIsBack() throws {
    let mac = try Mac()
    defer { mac.remove() }
    _ = try mac.start()
    try mac.lose()
    try ConfigFile.startWithoutLostSettings(in: mac.folder)
    #expect(try mac.start() == .defaults)
    try mac.write(chosen)
    try ConfigFile.startWithoutLostSettings(in: mac.folder)
    #expect(try Data(contentsOf: mac.file) == Data(chosen.utf8))
    try mac.lose()
    #expect(throws: ConfigFileError.self) { try mac.start() }
}

@Test func startingWithoutTheFileDoesNothingForANewPerson() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    try ConfigFile.startWithoutLostSettings(in: mac.folder)
    #expect(!ConfigFile.exists(in: mac.folder))
}

@Test func aClockSetBackIsAddedToATimedHideOnceTheFileIsBack() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let steady = ContinuousClock.now
    try ConfigFile.setAppHide(
        "com.example.Vault",
        duration: .oneHour,
        dataDirectory: mac.folder,
        now: start
    )
    let saved = try Data(contentsOf: mac.file)
    let end = try ConfigFile.load(dataDirectory: mac.folder).claudeHidden.intervals.map(\.end).max()
    var clock = AppHideClock(now: start, steady: steady)
    let back = start.addingTimeInterval(-600)
    try mac.lose()
    #expect(throws: ConfigFileError.self) {
        try clock.check(dataDirectory: mac.folder, now: back, steady: steady + .seconds(5))
    }
    try saved.write(to: mac.file)
    try clock.check(
        dataDirectory: mac.folder,
        now: back.addingTimeInterval(5),
        steady: steady + .seconds(10)
    )
    let hides = try ConfigFile.load(dataDirectory: mac.folder).claudeHidden
    #expect(hides.intervals.map(\.start).min() ?? .distantFuture <= back)
    #expect(hides.intervals.map(\.end).max() == end)
}

@Test func aCallKeepsTheHidesReadJustBeforeTheFileWentMissing() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let start = ContinuousClock.now
    let rules = CallHideRules()
    let before = try rules.filter(in: mac.folder, now: start)
    #expect(before.bundleIDs == ["com.example.Vault"])
    try mac.lose()
    for second in [1, 60, 3_600] {
        #expect(try rules.filter(in: mac.folder, now: start + .seconds(second)) == before)
    }
    try mac.write("{}")
    #expect(try rules.filter(in: mac.folder, now: start + .seconds(3_601)).bundleIDs.isEmpty)
}

@Test func aCallDoesNotKeepHidesFromAnEarlierTimeTheFileWasMissing() throws {
    let mac = try Mac(settings: "{}")
    defer { mac.remove() }
    let start = ContinuousClock.now
    let rules = CallHideRules()
    _ = try rules.filter(in: mac.folder, now: start)
    try mac.lose()
    #expect(try rules.filter(in: mac.folder, now: start + .seconds(1)).bundleIDs.isEmpty)
    try mac.write(chosen)
    rules.settingsAreThere()
    try mac.lose()
    #expect(throws: ConfigFileError.self) {
        try rules.filter(in: mac.folder, now: start + .seconds(3_600))
    }
}

@Test func hidesReadTooLongAgoDoNotCountForACall() throws {
    let mac = try Mac()
    defer { mac.remove() }
    let start = ContinuousClock.now
    let rules = CallHideRules()
    _ = try rules.filter(in: mac.folder, now: start)
    try mac.lose()
    #expect(throws: ConfigFileError.self) {
        try rules.filter(in: mac.folder, now: start + .seconds(6))
    }
    #expect(throws: ConfigFileError.self) { try CallHideRules().filter(in: mac.folder, now: start) }
}

@Test func aHideCarriesOnWhenRecallOpensWithoutTheFileAndAnEarlierClock() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let steady = ContinuousClock.now
    try ConfigFile.setAppHide(
        "com.example.Vault",
        duration: .oneHour,
        dataDirectory: mac.folder,
        now: start
    )
    let saved = try Data(contentsOf: mac.file)
    try AppStatusFile.write(
        AppStatus(
            pid: 1,
            version: "1",
            accessibilityTrusted: true,
            state: .paused,
            writtenAt: start.addingTimeInterval(600)
        ),
        in: mac.folder
    )
    try mac.lose()
    let back = start.addingTimeInterval(-3_600)
    var clock = AppHideClock.resuming(in: mac.folder, now: back, steady: steady)
    try saved.write(to: mac.file)
    try clock.check(
        dataDirectory: mac.folder,
        now: back.addingTimeInterval(300),
        steady: steady + .seconds(300)
    )
    let hidden = try ConfigFile.load(dataDirectory: mac.folder).claudeHidden
    let used = back.addingTimeInterval(600)
    #expect(hidden.hides(bundleID: "com.example.Vault", url: nil, at: used, through: used))
}

@Test(arguments: [false, true])
func aFolderThatCannotBeReadIsNoSignOfASettingsFile(hasSettings: Bool) throws {
    let mac = try Mac(settings: hasSettings ? chosen : nil)
    let files = FileManager.default
    func allow(_ mode: Int) throws {
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: mac.folder.path)
    }
    defer {
        try? allow(0o700)
        mac.remove()
    }
    #expect(ConfigFile.isGone(in: mac.folder) != hasSettings)
    try allow(0)
    #expect(!ConfigFile.isGone(in: mac.folder))
    try? SettingsFileMark.keep(in: mac.folder)
    try allow(0o700)
    #expect(!SettingsFileMark.isMarked(in: mac.folder))
    #expect(!SettingsFileMark.settingsAreLost(in: mac.folder))
    #expect(try mac.start().bundleIDs.contains("com.example.Diary") == hasSettings)
    #expect(SettingsFileMark.isMarked(in: mac.folder) == hasSettings)
}

@Test func theCommandsDoNotSayThatARunningRecallStopped() throws {
    let mac = try Mac()
    defer { mac.remove() }
    _ = try mac.start()
    try mac.lose()
    let error = #expect(throws: ConfigFileError.self) { try mac.start() }
    let text = try #require(error).description
    #expect(text.hasPrefix(ConfigFileError.lost))
    #expect(!text.contains("doesn't record or answer"))
    #expect(text.contains("the next time it starts"))
    #expect(text.contains("Don't create or change the file."))
    #expect(text.contains("Look in the Recall menu"))
    #expect(!text.contains("Start Without It"))
}

@Test func aFileThatWasReadCountsEvenIfItCannotBeSeenRightAfter() throws {
    let mac = try Mac(settings: nil)
    let files = FileManager.default
    func allow(_ mode: Int) throws {
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: mac.folder.path)
    }
    defer {
        try? allow(0o700)
        mac.remove()
    }
    try allow(0)
    try? SettingsFileMark.keep(in: mac.folder, wasRead: true)
    try allow(0o700)
    #expect(SettingsFileMark.settingsAreLost(in: mac.folder))
    #expect(throws: ConfigFileError.self) { try mac.start() }
}

@Test func theFirstSettingsFileWrittenDuringAReadIsNotLost() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    let data = try ConfigFile.saved(in: mac.folder) {
        try mac.write(chosen)
        try SettingsFileMark.keep(in: mac.folder)
    }
    #expect(data == Data(chosen.utf8))
    try mac.lose()
    #expect(throws: ConfigFileError.self) { try ConfigFile.saved(in: mac.folder) }
}

@Test func aFileThatGoesDuringAReadIsStillLost() throws {
    let mac = try Mac(settings: nil)
    defer { mac.remove() }
    #expect(throws: ConfigFileError.self) {
        try ConfigFile.saved(in: mac.folder) {
            try mac.write(chosen)
            try SettingsFileMark.keep(in: mac.folder)
            try mac.lose()
        }
    }
}
