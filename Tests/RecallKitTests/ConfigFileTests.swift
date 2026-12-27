import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

private func folder(withConfig json: String?) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-config-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let json {
        try Data(json.utf8).write(to: ConfigFile.url(in: folder))
    }
    return folder
}

@Test func noConfigFileMeansDefaults() throws {
    let directory = try folder(withConfig: nil)
    #expect(try ConfigFile.load(dataDirectory: directory) == RecallConfig(dataDirectory: directory))
}

@Test func configLinkToMissingFileIsAnError() throws {
    let directory = try folder(withConfig: nil)
    try FileManager.default.createSymbolicLink(
        atPath: ConfigFile.url(in: directory).path,
        withDestinationPath: directory.appendingPathComponent("missing/config.json").path
    )
    #expect(throws: ConfigFileError.self) {
        _ = try ConfigFile.load(dataDirectory: directory)
    }
}

@Test func configLinkToMissingFileStillCountsAsAFile() throws {
    let directory = try folder(withConfig: nil)
    #expect(!ConfigFile.exists(in: directory))
    try FileManager.default.createSymbolicLink(
        atPath: ConfigFile.url(in: directory).path,
        withDestinationPath: directory.appendingPathComponent("missing/config.json").path
    )
    #expect(ConfigFile.exists(in: directory))
}

@Test func configFileAddsAppsAndHostsOnTopOfTheDefaults() throws {
    let directory = try folder(
        withConfig: """
            {"excludedBundleIDs": ["com.example.BankApp"],
             "excludedHosts": ["mycreditunion.org"],
             "captureIntervalSeconds": 5}
            """
    )

    let config = try ConfigFile.load(dataDirectory: directory)

    #expect(config.captureInterval == 5)
    #expect(config.exclusions.bundleIDs.isSuperset(of: ExclusionList.defaults.bundleIDs))
    #expect(config.exclusions.hosts.contains("chase.com"))
    let reason = config.exclusions.exclusionReason(
        bundleID: "com.apple.Safari",
        windowTitle: "Login",
        url: "https://online.mycreditunion.org/"
    )
    #expect(reason == .blockedHost("mycreditunion.org"))
    let app = config.exclusions.exclusionReason(
        bundleID: "com.example.bankapp",
        windowTitle: "",
        url: nil
    )
    #expect(app == .blockedApp(bundleID: "com.example.bankapp"))
}

@Test(arguments: [
    ("{not json", "not valid JSON"),
    ("[\"bank.com\"]", "JSON object"),
    ("{\"excludedHost\": [\"bank.com\"]}", "Unknown keys: excludedHost"),
    ("{\"excludedHosts\": \"bank.com\"}", "excludedHosts must be a list"),
    ("{\"captureIntervalSeconds\": 0.1}", "at least 0.5"),
])
func brokenConfigFileIsAClearError(json: String, expectedText: String) throws {
    let directory = try folder(withConfig: json)
    do {
        _ = try ConfigFile.load(dataDirectory: directory)
        Issue.record("expected an error for \(json)")
    } catch let error as ConfigFileError {
        #expect(error.description.contains(expectedText))
        #expect(error.description.contains("config.json"))
    }
}

@Test(arguments: [
    "{not json", "[]", "{\"typo\": 1}", "{\"excludedHosts\": 1}", "{\"captureIntervalSeconds\": 0}",
    "{\"server\": {\"port\": 0}}", "{\"hotKeys\": {\"pause\": \"p\"}}", "link", "missing link",
    "hard link", "folder", "unreadable",
])
func noBrokenConfigFileMessageSaysToDeleteIt(problem: String) throws {
    let isSettingsProblem = problem.hasPrefix("{") || problem == "[]"
    let directory = try folder(withConfig: isSettingsProblem ? problem : nil)
    let file = ConfigFile.url(in: directory)
    let manager = FileManager.default
    switch problem {
    case "link":
        let target = directory.appendingPathComponent("real.json")
        try Data("{}".utf8).write(to: target)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
    case "missing link":
        let target = directory.appendingPathComponent("missing.json")
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
    case "hard link":
        let target = directory.appendingPathComponent("real.json")
        try Data("{}".utf8).write(to: target)
        try manager.linkItem(at: target, to: file)
    case "folder":
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
    case "unreadable":
        try Data("{}".utf8).write(to: file)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    default: break
    }
    let uses: [() throws -> Void] = [
        { _ = try ConfigFile.load(dataDirectory: directory) },
        { try ConfigFile.setServerEnabled(true, dataDirectory: directory) },
        { try ConfigFile.setAppHide("test.app", duration: .always, dataDirectory: directory) },
    ]
    for use in uses {
        let error = try #require(throws: ConfigFileError.self) { try use() }
        let message = String(describing: error)
        #expect(message.contains("Fix the file"))
        #expect(message.contains("Do not delete it"))
        #expect(message.contains("If it is linked") != isSettingsProblem)
        let rest = message.replacingOccurrences(of: "Do not delete it", with: "").lowercased()
        for advice in ["delete", "remove", "reset", "start over"] {
            #expect(!rest.contains(advice), "\(message)")
        }
    }
}

@Test func configShowCoversEveryArea() throws {
    var config = RecallConfig(dataDirectory: URL(fileURLWithPath: "/made-up-recall-folder"))
    config.server = ServerSettings(enabled: true, port: 4040)
    config.audio = AudioSettings(multilingual: true)
    config.hotKeys = HotKeySettings(callMode: "")

    let lines = ConfigSummary.lines(config: config, hardware: .light)

    #expect(
        lines.contains {
            $0.hasPrefix("Transcription: Parakeet v3") && $0.hasSuffix("no (live names only)")
        }
    )
    #expect(lines.contains("Server:        on at 127.0.0.1:4040, browser origins allowed: none"))
    #expect(
        lines.contains(
            "Hot keys:      pause ctrl+opt+cmd+R, call mode off, search opt+F, "
                + "context off, pin off, replay off"
        )
    )
    #expect(lines.contains { $0.hasPrefix("Visual record: on, scale 0.5") })
    #expect(
        lines.contains(
            "Storage:       budget 20.0 GB, or what it already uses when space is low; when full, "
                + "the oldest video goes first, then the oldest audio, and text is kept"
        )
    )
}

@Test func theSummaryExplainsTheScreenSharingFilter() {
    var config = RecallConfig(dataDirectory: URL(fileURLWithPath: "/made-up-recall-folder"))
    let empty = ConfigSummary.lines(config: config, hardware: .light)
    #expect(empty.contains("Screen filter, apps:  none"))
    #expect(empty.contains("Screen filter, sites: none"))
    config.claudeHidden = ShareFilter(
        bundleIDs: ["com.apple.Notes", "com.tinyspeck.slackmacgap"],
        hosts: ["bank.example"]
    )

    let lines = ConfigSummary.lines(config: config, hardware: .light)

    #expect(
        lines.contains("Screen filter, apps:  com.apple.Notes, com.tinyspeck.slackmacgap")
    )
    #expect(lines.contains("Screen filter, sites: bank.example"))
    #expect(lines.contains { $0.contains("Claude and other Recall MCP clients") })
    #expect(lines.contains { $0.contains("recall context, recall search and the full-token API") })
    #expect(lines.contains { $0.contains("Recording, audio transcripts and the local search") })
    #expect(lines.contains { $0.contains("stays hidden after it ends") })
}

@Test func hidingAnAppFromClaudeKeepsTheRestOfTheConfigFile() throws {
    let directory = try folder(
        withConfig: """
            {"claudeHiddenBundleIDs": ["com.apple.Notes"], "excludedHosts": ["mycreditunion.org"]}
            """
    )
    defer { try? FileManager.default.removeItem(at: directory) }

    try ConfigFile.setAppHide(
        "com.tinyspeck.slackmacgap",
        duration: .always,
        dataDirectory: directory
    )
    try ConfigFile.setAppHide("COM.apple.notes", duration: .always, dataDirectory: directory)

    let config = try ConfigFile.load(dataDirectory: directory)
    #expect(config.claudeHidden.bundleIDs == ["com.apple.Notes", "com.tinyspeck.slackmacgap"])
    #expect(config.exclusions.hosts.contains("mycreditunion.org"))
}

@Test func hidingAnAppFromClaudeWritesAConfigFileWhenThereIsNone() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }

    try ConfigFile.setAppHide("com.apple.Notes", duration: .always, dataDirectory: directory)

    let hidden = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(hidden.bundleIDs == ["com.apple.Notes"])
}

@Test func theServerSwitchKeepsTheRestOfTheConfigFile() throws {
    let directory = try folder(
        withConfig: """
            {"excludedHosts": ["mycreditunion.org"], "server": {"port": 4000}}
            """
    )
    defer { try? FileManager.default.removeItem(at: directory) }

    try ConfigFile.setServerEnabled(true, dataDirectory: directory)
    let on = try ConfigFile.load(dataDirectory: directory)
    #expect(on.server == ServerSettings(enabled: true, port: 4000))
    #expect(on.exclusions.hosts.contains("mycreditunion.org"))

    try ConfigFile.setServerEnabled(false, dataDirectory: directory)
    #expect(try ConfigFile.load(dataDirectory: directory).server.isEnabled == false)
}

@Test func theServerSwitchWritesAConfigFileWhenThereIsNone() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }

    try ConfigFile.setServerEnabled(true, dataDirectory: directory)

    #expect(try ConfigFile.load(dataDirectory: directory).server.isEnabled)
}

@Test func theServerSwitchLeavesABrokenConfigFileAlone() throws {
    let directory = try folder(withConfig: "{not json")
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(throws: ConfigFileError.self) {
        try ConfigFile.setServerEnabled(true, dataDirectory: directory)
    }
    let text = try String(contentsOf: ConfigFile.url(in: directory), encoding: .utf8)
    #expect(text == "{not json")
}

@Test func browserAudioRequiresExplicitPrivateWindowsAndAllowsReverting() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }
    let defaults = try ConfigFile.BrowserAudio(dataDirectory: directory)
    #expect(!defaults.enabled && !defaults.privateWindows)
    #expect(throws: ConfigFile.BrowserAudio.Failure.requiresPrivateWindows) {
        try defaults.save(true)
    }
    #expect(!ConfigFile.exists(in: directory))
    let file = ConfigFile.url(in: directory)
    try Data(#"{"recordUnverifiedBrowserAudio":true,"recordPrivateWindows":false}"#.utf8).write(
        to: file
    )
    let saved = try ConfigFile.BrowserAudio(dataDirectory: directory)
    #expect(saved.enabled && !saved.privateWindows)
    try saved.save(false)
    let exclusions = try ConfigFile.load(dataDirectory: directory).exclusions
    #expect(!exclusions.recordsUnverifiedBrowserAudio && !exclusions.recordsPrivateWindows)
}

@Test func browserAudioChangesOnlyTheSavedOptIn() throws {
    let directory = try folder(
        withConfig: """
            {"recordPrivateWindows":true,"excludedHosts":["bank.example"],
             "excludedBundleIDs":["example.excluded"],"server":{"port":4040},
             "audio":{"retentionDays":15},"captureIntervalSeconds":2}
            """
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let control = RecordingControl(dataDirectory: directory)
    try control.write(RecordingState(paused: true, callMode: false))
    let before = try Data(contentsOf: control.fileURL)
    let initial = try ConfigFile.load(dataDirectory: directory)
    for value in [true, false] {
        let saved = try ConfigFile.BrowserAudio(dataDirectory: directory)
        #expect(saved.enabled != value && saved.privateWindows)
        try saved.save(value)
        var expected = initial
        expected.exclusions.recordsUnverifiedBrowserAudio = value
        #expect(try ConfigFile.load(dataDirectory: directory) == expected)
        #expect(try Data(contentsOf: control.fileURL) == before)
    }
}

@Test func browserAudioRefusesStaleOrCorruptSettings() throws {
    let directory = try folder(withConfig: #"{"recordPrivateWindows":true}"#)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = ConfigFile.url(in: directory)
    let saved = try ConfigFile.BrowserAudio(dataDirectory: directory)
    try ConfigFile.setServerEnabled(true, dataDirectory: directory)
    #expect(throws: ConfigFile.BrowserAudio.Failure.changed) { try saved.save(true) }
    #expect(try ConfigFile.load(dataDirectory: directory).server.isEnabled)
    for invalid in ["{", #"{"captureIntervalSeconds":0}"#, #"{"recordPrivateWindows":"yes"}"#] {
        let bytes = Data(invalid.utf8)
        try bytes.write(to: file)
        #expect(throws: UserSettingsError.self) {
            try ConfigFile.BrowserAudio(dataDirectory: directory)
        }
        #expect(throws: ConfigFile.BrowserAudio.Failure.changed) { try saved.save(true) }
        #expect(try Data(contentsOf: file) == bytes)
    }
    try FileManager.default.removeItem(at: file)
    #expect(throws: ConfigFile.BrowserAudio.Failure.changed) { try saved.save(true) }
    #expect(!ConfigFile.exists(in: directory))
}

@Test func browserAudioRefusesLinksAndConcurrentWrites() throws {
    let directory = try folder(withConfig: #"{"recordPrivateWindows":true}"#)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = ConfigFile.url(in: directory)
    let contents = try Data(contentsOf: file)
    let saved = try ConfigFile.BrowserAudio(dataDirectory: directory)
    try ProcessLock.withConfigurationLock(in: directory) {
        #expect(throws: StorageError.self) { try saved.save(true) }
        #expect(throws: StorageError.self) {
            try ConfigFile.setServerEnabled(true, dataDirectory: directory)
        }
    }
    #expect(try Data(contentsOf: file) == contents)
    let target = directory.appendingPathComponent("original")
    try FileManager.default.moveItem(at: file, to: target)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    #expect(throws: ConfigFile.BrowserAudio.Failure.unsafeFile) { try saved.save(true) }
    #expect(try Data(contentsOf: target) == contents)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
}

@Test func browserAudioRejectsRedirectedAndNonregularConfigLocks() throws {
    let directory = try folder(withConfig: #"{"recordPrivateWindows":true}"#)
    defer { try? FileManager.default.removeItem(at: directory) }
    let outside = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: outside) }
    let file = ConfigFile.url(in: directory)
    let initial = try Data(contentsOf: file)
    let saved = try ConfigFile.BrowserAudio(dataDirectory: directory)
    let lock = directory.appendingPathComponent("config.json.lock", isDirectory: false)
    let target = outside.appendingPathComponent("sentinel")
    let files = FileManager.default

    func refused() throws {
        #expect(throws: StorageError.self) { try saved.save(true) }
        #expect(throws: StorageError.self) {
            try ConfigFile.setServerEnabled(true, dataDirectory: directory)
        }
        #expect(try Data(contentsOf: file) == initial)
    }

    try files.createSymbolicLink(at: lock, withDestinationURL: target)
    try refused()
    #expect(!files.fileExists(atPath: target.path))
    let sentinel = Data("unchanged".utf8)
    try sentinel.write(to: target)
    try refused()
    try files.removeItem(at: lock)
    try files.linkItem(at: target, to: lock)
    try refused()
    #expect(try Data(contentsOf: target) == sentinel)
    try files.removeItem(at: lock)
    try files.createDirectory(at: lock, withIntermediateDirectories: false)
    try refused()
}

@Test func timedScreenFilterProtectsPastButReleasesFutureAfterRestart() throws {
    let directory = try folder(withConfig: #"{"claudeHiddenHosts":["private.example"]}"#)
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let id = "example.Editor"
    try ConfigFile.setAppHide(id, duration: .fifteenMinutes, dataDirectory: directory, now: start)
    try ConfigFile.setServerEnabled(false, dataDirectory: directory)
    let filter = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(filter.hides(bundleID: id, url: nil, at: start))
    #expect(filter.hides(bundleID: id, url: nil, at: start.addingTimeInterval(-3)))
    #expect(!filter.hides(bundleID: id, url: nil, at: start.addingTimeInterval(-3.1)))
    #expect(
        filter.hides(bundleID: id + ".webapp.Child", url: nil, at: start.addingTimeInterval(899))
    )
    let end = start.addingTimeInterval(900)
    #expect(filter.activeAppHides(now: start).first?.until == end)
    #expect(filter.activeAppHides(now: end).isEmpty)
    #expect(!filter.hides(bundleID: id, url: nil, at: end))
    #expect(filter.hides(bundleID: id, url: "https://private.example", at: end))
    #expect(!filter.hides(bundleID: "example.Other", url: nil, at: start))
}

@Test func changingAndEndingTimersKeepsEarlierScreenContentProtected() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let id = "example.Editor"
    func set(_ duration: AppHideDuration?, after seconds: Double) throws {
        let rule = try ConfigFile.load(dataDirectory: directory).claudeHidden.activeAppHides(
            now: start.addingTimeInterval(seconds)
        ).first
        try ConfigFile.setAppHide(
            id,
            duration: duration,
            dataDirectory: directory,
            latest: LatestRecord(before: .distantFuture, time: nil),
            now: start.addingTimeInterval(seconds),
            replacing: rule
        )
    }
    try set(.oneHour, after: 0)
    try set(.fifteenMinutes, after: 10)
    let edited = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(edited.activeAppHides(now: start.addingTimeInterval(20)).count == 1)
    #expect(
        edited.activeAppHides(now: start.addingTimeInterval(20)).first?.until
            == start.addingTimeInterval(910)
    )
    try set(nil, after: 30)
    try set(.always, after: 100)
    let always = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(always.hides(bundleID: id, url: nil, at: start.addingTimeInterval(-100)))
    #expect(always.hides(bundleID: id, url: nil, at: start.addingTimeInterval(5000)))
    try set(nil, after: 120)
    let removed = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(removed.hides(bundleID: id, url: nil, at: start.addingTimeInterval(29)))
    #expect(!removed.hides(bundleID: id, url: nil, at: start.addingTimeInterval(30)))
    #expect(!removed.hides(bundleID: id, url: nil, at: start.addingTimeInterval(120)))
}

@Test func untilTomorrowStopsAtLocalMidnightOnTheShortSpringDay() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
    let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
    try ConfigFile.setAppHide(
        "example.Editor",
        duration: .untilTomorrow,
        dataDirectory: directory,
        now: start,
        calendar: calendar
    )
    let filter = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(filter.activeAppHides(now: start).first?.until == start.addingTimeInterval(23 * 3600))
}

@Test func invalidTimedFiltersCannotBeSilentlyDroppedOnEdit() throws {
    let bad = #"{"aiHiddenIntervals":[{"bundleID":"example.Editor","start":12,"end":3}]}"#
    let directory = try folder(withConfig: bad)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: (any Error).self) {
        try ConfigFile.setAppHide("example.Other", duration: .always, dataDirectory: directory)
    }
    #expect(try Data(contentsOf: ConfigFile.url(in: directory)) == Data(bad.utf8))
}

@Test func replacingAlwaysWithATimerRequiresConsentBeforeHistoryBecomesVisible() throws {
    let directory = try folder(withConfig: nil)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = "example.Notes"
    try ConfigFile.setAppHide(app, duration: .always, dataDirectory: directory)
    let before = try ConfigFile.load(dataDirectory: directory).claudeHidden
    for duration: AppHideDuration? in [.fifteenMinutes, nil] {
        #expect(throws: ConfigFile.ReducedProtection.self) {
            try ConfigFile.setAppHide(app, duration: duration, dataDirectory: directory)
        }
        let unchanged = try ConfigFile.load(dataDirectory: directory).claudeHidden
        #expect(unchanged.hides(bundleID: app, url: nil, at: .distantPast))
    }
    try ConfigFile.setAppHide(
        app,
        duration: .fifteenMinutes,
        dataDirectory: directory,
        replacing: before.activeAppHides().first
    )
    let changed = try ConfigFile.load(dataDirectory: directory).claudeHidden
    #expect(!changed.hides(bundleID: app, url: nil, at: .distantPast))
    #expect(changed.hides(bundleID: app, url: nil, at: Date()))
}

@Test func editingHiddenAppsCannotChangeAnotherPrivacySetting() throws {
    let json = #"{"recordPrivateWindows":false,"recordPrivateWindows":true}"#
    let directory = try folder(withConfig: json)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = ConfigFile.url(in: directory)
    let original = try UserSettings.decode(from: Data(json.utf8))
    do {
        try ConfigFile.setAppHide("example.Notes", duration: .always, dataDirectory: directory)
        let settings = try UserSettings.decode(from: Data(contentsOf: file))
        #expect(settings.recordPrivateWindows == original.recordPrivateWindows)
        #expect(settings.claudeHiddenBundleIDs == ["example.Notes"])
    } catch {
        #expect(try Data(contentsOf: file) == Data(json.utf8))
    }
}
