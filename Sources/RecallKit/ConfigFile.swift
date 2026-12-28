import Darwin
import Foundation
import RecallCore
import RecallStorage

public enum ConfigFile {
    public static func url(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(UserSettings.fileName)
    }

    public static func exists(in dataDirectory: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url(in: dataDirectory).path)) != nil
    }

    package static func isGone(in dataDirectory: URL) -> Bool {
        !SettingsFileMark.hasSettings(in: dataDirectory)
    }

    public static func load(dataDirectory: URL) throws -> RecallConfig {
        let defaults = RecallConfig(dataDirectory: dataDirectory)
        let fileURL = url(in: dataDirectory)
        do {
            var config =
                try saved(in: dataDirectory)
                .map { try UserSettings.decode(from: $0).applied(to: defaults) }
                ?? defaults
            RecordChoiceFile.apply(to: &config, in: dataDirectory)
            config.claudeHidden.windowCopies = WindowCopyRules.shown(
                config,
                in: dataDirectory
            )
            return config
        } catch let error as ConfigFileError {
            throw error
        } catch let error as UserSettingsError {
            throw ConfigFileError(
                path: fileURL.path,
                reason: error.description,
                isSettingsProblem: true
            )
        } catch {
            throw ConfigFileError(
                path: fileURL.path,
                reason: error.localizedDescription
                    + " It must be an ordinary file that you can read, with no links to or from it. "
                    + "If it is linked, put a copy of the linked file in its place. "
                    + "If the linked file is missing, bring that back first."
            )
        }
    }

    package static func savedExclusions(in directory: URL) throws -> ExclusionList? {
        guard let data = try read(url(in: directory)) else { return nil }
        let defaults = RecallConfig(dataDirectory: directory)
        var config = try UserSettings.decode(from: data).applied(to: defaults)
        RecordChoiceFile.apply(to: &config, in: directory)
        return config.exclusions
    }

    package static func claudeFilter(in directory: URL) throws -> ShareFilter? {
        guard let data = try read(url(in: directory)) else { return nil }
        try? SettingsFileMark.keep(in: directory, wasRead: true)
        return try filter(from: data, in: directory)
    }

    package static func savedFilter(in directory: URL) throws -> ShareFilter? {
        try saved(in: directory).map { try filter(from: $0, in: directory) }
    }

    private static func filter(from data: Data, in directory: URL) throws -> ShareFilter {
        let defaults = RecallConfig(dataDirectory: directory)
        var config = try UserSettings.decode(from: data).applied(to: defaults)
        RecordChoiceFile.apply(to: &config, in: directory)
        config.claudeHidden.windowCopies = WindowCopyRules.shown(
            config,
            in: directory
        )
        return config.claudeHidden
    }

    public static func setServerEnabled(_ enabled: Bool, dataDirectory: URL) throws {
        try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: 0.25) {
            _ = try load(dataDirectory: dataDirectory)
            let fileURL = url(in: dataDirectory)
            let original = try saved(in: dataDirectory)
            let object = try original.map { try JSONSerialization.jsonObject(with: $0) }
            var fields = object as? [String: Any] ?? [:]
            var server = fields["server"] as? [String: Any] ?? [:]
            server["enabled"] = enabled
            fields["server"] = server
            let updated = try encode(fields)
            guard try read(fileURL) == original else { throw BrowserAudio.Failure.changed }
            try updated.write(to: fileURL, options: .atomic)
            try? SettingsFileMark.keep(in: dataDirectory)
        }
    }

    public struct ReducedProtection: Error {
        public let rule: ActiveAppHide
    }

    package struct HistoryNotChecked: Error, CustomStringConvertible {
        package init() {}

        package var description: String {
            "Recall can't check your history right now, so nothing changed. Try again in a moment."
        }
    }

    @discardableResult
    package static func setAppHide(
        _ bundleID: String,
        duration: AppHideDuration?,
        dataDirectory: URL,
        latest: LatestRecord? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        replacing approved: ActiveAppHide? = nil
    ) throws -> Date? {
        guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UserSettingsError.wrongType(key: "The app ID", needed: "filled in")
        }
        return try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: 0.25) {
            _ = try load(dataDirectory: dataDirectory)
            let file = url(in: dataDirectory)
            let original = try saved(in: dataDirectory)
            let data = original ?? Data("{}".utf8)
            let settings = try UserSettings.decode(from: data)
            let config = try settings.applied(to: RecallConfig(dataDirectory: dataDirectory))
            var filter = config.claudeHidden
            filter.setAppHide(bundleID, duration: duration, now: now, calendar: calendar)
            guard filter != config.claudeHidden else { return nil }
            if let rule = config.claudeHidden.activeAppHides(now: now).first(where: {
                $0.bundleID.lowercased() == bundleID.lowercased()
            }), rule != approved {
                let replacement = filter.activeAppHides(now: now).first {
                    $0.bundleID.lowercased() == bundleID.lowercased()
                }
                if replacement == nil
                    || (replacement?.until ?? .distantFuture) < (rule.until ?? .distantFuture)
                {
                    throw ReducedProtection(rule: rule)
                }
            }
            let chosen = filter.timerEnd(of: bundleID, now: now) ?? now
            var kept: Date?
            if let end = config.claudeHidden.timerEnd(of: bundleID, now: now), chosen < end {
                guard let last = latest?.kept(until: end, now: now) else {
                    throw HistoryNotChecked()
                }
                if last > chosen {
                    filter = config.claudeHidden
                    filter.setAppHide(
                        bundleID,
                        duration: duration,
                        now: now,
                        calendar: calendar,
                        keepingUntil: last
                    )
                    kept = filter.timersRun(of: bundleID, through: last)
                }
            }
            try save(filter, over: settings, from: original, to: file)
            return kept
        }
    }

    package static func exclusions(
        in dataDirectory: URL,
        inUse list: ExclusionList? = nil
    ) throws -> [ExclusionEntry] {
        let file = url(in: dataDirectory)
        let data = try saved(in: dataDirectory)
        if data == nil { try requireNothingLost(from: file, inUse: list) }
        let settings = try data.map { try UserSettings.decode(from: $0) } ?? UserSettings()
        return settings.excludedBundleIDs.map(ExclusionEntry.app)
            + settings.excludedHosts.map(ExclusionEntry.site)
    }

    package static func useSaved(in context: inout CaptureContext) throws {
        let saved = try load(dataDirectory: context.dataDirectory)
        try requireLimitsKept(in: saved, from: context)
        context = CaptureContext(
            config: saved,
            hardware: context.hardware,
            database: context.database,
            mediaFiles: context.mediaFiles
        )
    }

    package static func useSavedLimits(in context: inout CaptureContext) throws {
        let saved = try load(dataDirectory: context.dataDirectory)
        try requireLimitsKept(in: saved, from: context)
        context.config.visualRecord.retentionDays = saved.visualRecord.retentionDays
        context.config.audio.retentionDays = saved.audio.retentionDays
        context.config.storage.textRetentionDays = saved.storage.textRetentionDays
        context.config.storage.budgetGB = saved.storage.budgetGB
        context.config.storage.deleteOldTextWhenFull = saved.storage.deleteOldTextWhenFull
    }

    private static func requireLimitsKept(
        in saved: RecallConfig,
        from context: CaptureContext
    ) throws {
        let limits = RetentionPolicy.resolve(config: saved, hardware: context.hardware)
        guard limits == context.retention || exists(in: context.dataDirectory) else {
            throw ConfigFileError(
                path: url(in: context.dataDirectory).path,
                reason: "It is missing, but Recall still uses time or space limits from it.",
                isMissing: true
            )
        }
    }

    package static func setExclusion(
        _ entry: ExclusionEntry,
        on: Bool,
        inUse list: ExclusionList? = nil,
        dataDirectory: URL
    ) throws -> ExclusionList {
        try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: 0.25) {
            let file = url(in: dataDirectory)
            let original = try saved(in: dataDirectory)
            if original == nil { try requireNothingLost(from: file, inUse: list) }
            let data = original ?? Data("{}".utf8)
            let settings = try UserSettings.decode(from: data)
            let defaults = RecallConfig(dataDirectory: dataDirectory)
            _ = try settings.applied(to: defaults)
            var expected = settings
            switch entry {
            case .app(let id):
                expected.excludedBundleIDs = changed(settings.excludedBundleIDs, id, on: on) {
                    ExclusionEntry.app($0).matches(entry)
                }
            case .site(let host):
                expected.excludedHosts = changed(settings.excludedHosts, host, on: on) {
                    ExclusionEntry.site($0).matches(entry)
                }
            }
            let applied = try expected.applied(to: defaults).exclusions
            guard expected != settings else { return applied }
            guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw UserSettingsError.notAnObject }
            fields["excludedBundleIDs"] = expected.excludedBundleIDs
            fields["excludedHosts"] = expected.excludedHosts
            let updated = try encode(fields)
            guard try UserSettings.decode(from: updated) == expected else {
                throw BrowserAudio.Failure.unsafeFile
            }
            guard try read(file) == original else { throw BrowserAudio.Failure.changed }
            try updated.write(to: file, options: .atomic)
            try? SettingsFileMark.keep(in: dataDirectory)
            return applied
        }
    }

    package static func leavePrivateWindowsOut(
        in dataDirectory: URL,
        waitingUpTo wait: TimeInterval = 0.25
    ) throws {
        let file = url(in: dataDirectory)
        guard let data = try read(file),
            try UserSettings.decode(from: data).recordPrivateWindows == true
        else { return }
        try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: wait) {
            guard let original = try read(file) else { return }
            var expected = try UserSettings.decode(from: original)
            guard expected.recordPrivateWindows == true else { return }
            guard
                var fields = try JSONSerialization.jsonObject(with: original) as? [String: Any]
            else { throw UserSettingsError.notAnObject }
            fields["recordPrivateWindows"] = false
            expected.recordPrivateWindows = false
            let updated = try encode(fields)
            guard try UserSettings.decode(from: updated) == expected else {
                throw BrowserAudio.Failure.unsafeFile
            }
            guard try read(file) == original else { throw BrowserAudio.Failure.changed }
            try updated.write(to: file, options: .atomic)
            try? SettingsFileMark.keep(in: dataDirectory)
        }
    }

    static func requireNothingLost(
        from file: URL,
        inUse list: ExclusionList?
    ) throws {
        guard let list, list.hasOwnEntries else { return }
        throw ConfigFileError(
            path: file.path,
            reason: "It is missing, but Recall still uses apps or websites from it.",
            isMissing: true
        )
    }

    private static func changed(
        _ list: [String],
        _ value: String,
        on: Bool,
        isSame: (String) -> Bool
    ) -> [String] {
        guard on else { return list.filter { !isSame($0) } }
        return list.contains(where: isSame) ? list : list + [value]
    }

    static func extendAppHides(
        from old: Date,
        to new: Date,
        unseen: TimeInterval,
        dataDirectory: URL
    ) throws {
        try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: 0.25) {
            let file = url(in: dataDirectory)
            guard let original = try saved(in: dataDirectory) else { return }
            let settings = try UserSettings.decode(from: original)
            let config = try settings.applied(to: RecallConfig(dataDirectory: dataDirectory))
            var filter = config.claudeHidden
            filter.extendAppHides(from: old, to: new, unseen: unseen)
            guard filter != config.claudeHidden else { return }
            try save(filter, over: settings, from: original, to: file)
        }
    }

    private static func save(
        _ filter: ShareFilter,
        over settings: UserSettings,
        from original: Data?,
        to file: URL
    ) throws {
        let data = original ?? Data("{}".utf8)
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw UserSettingsError.notAnObject }
        fields["claudeHiddenBundleIDs"] = filter.bundleIDs
        if !filter.intervals.isEmpty {
            fields["aiHiddenIntervals"] = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(filter.intervals)
            )
        } else {
            fields.removeValue(forKey: "aiHiddenIntervals")
        }
        let updated = try encode(fields)
        var expected = settings
        expected.claudeHiddenBundleIDs = filter.bundleIDs
        expected.aiHiddenIntervals = filter.intervals
        guard try UserSettings.decode(from: updated) == expected else {
            throw BrowserAudio.Failure.unsafeFile
        }
        guard try read(file) == original else { throw BrowserAudio.Failure.changed }
        try updated.write(to: file, options: .atomic)
        try? SettingsFileMark.keep(in: file.deletingLastPathComponent())
    }

    package static func startWithoutLostSettings(in dataDirectory: URL) throws {
        try ProcessLock.withConfigurationLock(in: dataDirectory, timeout: 5) {
            guard SettingsFileMark.settingsAreLost(in: dataDirectory) else { return }
            try SettingsFileMark.startEmpty(in: dataDirectory)
        }
    }

    package static func requireSettings(in dataDirectory: URL) throws {
        guard SettingsFileMark.settingsAreLost(in: dataDirectory) else { return }
        throw lost(in: dataDirectory)
    }

    private static func lost(in dataDirectory: URL) -> ConfigFileError {
        ConfigFileError(
            path: url(in: dataDirectory).path,
            reason: "It is missing.",
            isMissing: true,
            isLost: true
        )
    }

    static func saved(
        in dataDirectory: URL,
        beforeLookingForTheMark: () throws -> Void = {}
    ) throws -> Data? {
        let file = url(in: dataDirectory)
        var data = try read(file)
        if data == nil {
            try requireSettings(in: dataDirectory)
            data = try read(file)
        }
        if data == nil {
            try beforeLookingForTheMark()
            guard SettingsFileMark.isMarked(in: dataDirectory) else { return nil }
            data = try read(file)
        }
        guard data != nil else { throw lost(in: dataDirectory) }
        try? SettingsFileMark.keep(in: dataDirectory, wasRead: true)
        return data
    }

    private static func encode(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: fields,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    package struct BrowserAudio {
        package enum Failure: Error { case changed, requiresPrivateWindows, unsafeFile }
        package let enabled: Bool
        package let privateWindows: Bool
        private let directory: URL
        private let original: Data?

        package init(dataDirectory: URL) throws {
            directory = dataDirectory
            let data = try ConfigFile.saved(in: dataDirectory)
            original = data
            let settings = try data.map { try UserSettings.decode(from: $0) } ?? UserSettings()
            var config = try settings.applied(to: RecallConfig(dataDirectory: dataDirectory))
            RecordChoiceFile.apply(to: &config, in: dataDirectory)
            enabled = config.exclusions.recordsUnverifiedBrowserAudio
            privateWindows = config.exclusions.recordsPrivateWindows
        }

        package func save(_ value: Bool) throws {
            guard !value || privateWindows else { throw Failure.requiresPrivateWindows }
            guard value != enabled else { return }
            guard let original,
                var fields = try JSONSerialization.jsonObject(with: original) as? [String: Any]
            else { throw Failure.unsafeFile }
            fields["recordUnverifiedBrowserAudio"] = value
            let updated = try ConfigFile.encode(fields)
            var expected = try UserSettings.decode(from: original)
            expected.recordUnverifiedBrowserAudio = value
            guard try UserSettings.decode(from: updated) == expected else {
                throw Failure.unsafeFile
            }
            let file = ConfigFile.url(in: directory)
            try ProcessLock.withConfigurationLock(in: directory, timeout: 0) {
                guard try ConfigFile.read(file) == original else { throw Failure.changed }
                try updated.write(to: file, options: .atomic)
            }
        }
    }

    static func read(_ file: URL) throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw BrowserAudio.Failure.unsafeFile
        }
        let handle = FileHandle(fileDescriptor: fd)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
        else { throw BrowserAudio.Failure.unsafeFile }
        return try handle.readToEnd() ?? Data()
    }
}

public struct ConfigFileError: Error, Equatable, CustomStringConvertible {
    public var path: String
    public var reason: String
    package var isSettingsProblem = false
    package var isMissing = false
    package var isLost = false

    package static let lost = "Recall's settings file is missing: "

    public var description: String {
        guard !isLost else {
            return Self.lost + path + " It held your excluded and hidden apps. Until it's back, "
                + "AI apps get no answers, and Recall won't record the next time it starts. "
                + "Only the person who uses this Mac can fix this. Don't create or change the "
                + "file. Look in the Recall menu, or open Recall if it's closed."
        }
        return
            "Cannot use \(path): \(reason) Fix the file, then run recall config show to check it. "
            + "Do not delete it, because it holds your hidden apps and other privacy settings."
    }
}
