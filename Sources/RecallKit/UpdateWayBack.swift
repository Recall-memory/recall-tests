import Darwin
import Foundation
import RecallCore
import RecallStorage
import Security

package struct UpdateWayBack: Sendable {
    package struct Record: Codable, Equatable, Sendable {
        package let app: String
        package let version: String
        package let schema: Int
        package let code: Data
        package let owner: Int32
        package let ownerStart: Date?
        package let hadLibrary: Bool
        package let savedAt: Date
        package let settings: [String]
    }

    package struct Result: Codable, Equatable, Sendable {
        package enum Outcome: String, Codable, Sendable {
            case wentBack = "went-back"
            case historyChanged = "history-changed"
            case settingsChanged = "settings-changed"
            case choiceNotSaved = "choice-not-saved"
            case couldNotGoBack = "could-not-go-back"
        }

        package let outcome: Outcome
        package let failed: String
        package let version: String
        package let at: Date

        package init(outcome: Outcome, failed: String, version: String, at: Date) {
            self.outcome = outcome
            self.failed = failed
            self.version = version
            self.at = at
        }

        package var line: String {
            switch outcome {
            case .wentBack:
                "Recall \(failed) didn’t start, so Recall went back to \(version). Your history and settings are still here. Recall won’t install \(failed) by itself again."
            case .settingsChanged:
                "Recall \(failed) didn’t start, and nothing is being recorded. Recall didn’t go back to \(version), because it can’t read a setting that \(failed) saved and might record or share something you chose to keep out. Your history is still on this Mac. Install the newest Recall when it’s available."
            case .choiceNotSaved:
                "Recall \(failed) didn’t start properly, and nothing is being recorded. Recall didn’t go back to \(version), because your last change to recording may not be saved and \(version) might record something you chose to keep out. Your history is still on this Mac. If your disk is full, free up some space first. Then open Recall. It may start recording, so pause it again if you want it paused."
            case .historyChanged:
                "Recall \(failed) didn’t start, and nothing is being recorded. Recall didn’t go back to \(version), because \(failed) may have changed how your history is stored and \(version) might not read it safely. Your history is still on this Mac. Don’t delete Recall’s data. Install the newest Recall when it’s available."
            case .couldNotGoBack:
                "Recall \(failed) didn’t start, and Recall couldn’t put \(version) back. Nothing is being recorded. Your history is still on this Mac. Don’t delete Recall’s data. Download Recall again and replace the copy in the same folder."
            }
        }
    }

    package enum Failure: Error, Equatable {
        case unavailable, invalidBundle, changed, historyChanged, settingsChanged, choiceNotSaved,
            inUse
    }

    package static let folderName = "update-way-back"
    static let copyName = "Previous"
    static let recordName = "record.json"
    static let resultName = "result.json"

    package let folder: URL
    let seal: @Sendable (URL) throws -> Data
    let clone: @Sendable (URL, URL) throws -> Void

    package init(dataDirectory: URL) {
        self.init(
            dataDirectory: dataDirectory,
            seal: { try Self.codeHash(of: $0) },
            clone: Self.copy
        )
    }

    init(
        dataDirectory: URL,
        seal: @escaping @Sendable (URL) throws -> Data,
        clone: @escaping @Sendable (URL, URL) throws -> Void
    ) {
        folder = Self.realPath(dataDirectory)
            .appendingPathComponent(Self.folderName, isDirectory: true)
        self.seal = seal
        self.clone = clone
    }

    private static func realPath(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    var copy: URL { folder.appendingPathComponent(Self.copyName, isDirectory: true) }

    package var command: URL { copy.appendingPathComponent("Contents/MacOS/recall") }

    package func holds(_ code: Data) -> Bool { (try? seal(copy)) == code }

    @discardableResult
    package func prepare(bundle: URL, owner: Int32, hadLibrary: Bool, now: Date) throws
        -> Data
    {
        try makeFolder()
        let facts = try Self.facts(of: bundle)
        let code = try seal(bundle)
        let ownerStart = UpdateProcessProbe.inspect(owner).start
        if let saved = try? record(), saved.app == bundle.path, saved.code == code,
            saved.owner == owner, saved.ownerStart == ownerStart, saved.hadLibrary == hadLibrary,
            (try? seal(copy)) == code
        {
            return code
        }
        try forgetCopy()
        let staging = folder.appendingPathComponent(".copy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try clone(bundle, staging)
        guard try seal(staging) == code, try seal(bundle) == code else { throw Failure.changed }
        guard rename(staging.path, copy.path) == 0 else { throw Failure.unavailable }
        let record = Record(
            app: bundle.path,
            version: facts.version,
            schema: facts.schema,
            code: code,
            owner: owner,
            ownerStart: ownerStart,
            hadLibrary: hadLibrary,
            savedAt: now,
            settings: Self.settingNames(in: folder.deletingLastPathComponent())
        )
        try write(record, to: Self.recordName)
        return code
    }

    package func record() throws -> Record {
        try read(Record.self, from: Self.recordName)
    }

    package func result() -> Result? {
        try? read(Result.self, from: Self.resultName)
    }

    package func finish(_ result: Result) throws {
        try makeFolder()
        try write(result, to: Self.resultName)
    }

    package func forgetResult() {
        unlink(folder.appendingPathComponent(Self.resultName).path)
    }

    package func dismiss(pid: Int32) {
        guard let record = try? record(), record.owner != pid else { return }
        unlink(folder.appendingPathComponent(Self.recordName).path)
    }

    package func forgetCopy() throws {
        let manager = FileManager.default
        unlink(folder.appendingPathComponent(Self.recordName).path)
        for name in try manager.contentsOfDirectory(atPath: folder.path)
        where name == Self.copyName || name.hasPrefix(".copy-") {
            try manager.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    package func clearLeftover() {
        guard Self.exists(folder) else { return }
        try? ProcessLock.updateGuard.held(in: folder.deletingLastPathComponent(), timeout: 0) {
            if let saved = try? record(),
                let start = UpdateProcessProbe.inspect(saved.owner).start,
                saved.ownerStart == nil || saved.ownerStart == start
            {
                return
            }
            guard !UpdateWayBackGuard.Platform.runsAnything(in: copy) else { return }
            try forgetCopy()
        }
    }

    var isPreparing: Bool {
        let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        return names?.contains { $0.hasPrefix(".copy-") } == true
    }

    package func mayGoBack(_ record: Record, sawUpdate: Bool) throws {
        let app = URL(fileURLWithPath: record.app)
        guard Self.exists(app) else {
            if sawUpdate { throw Failure.historyChanged }
            return
        }
        guard let facts = try? Self.facts(of: app), facts.schema == record.schema else {
            throw Failure.historyChanged
        }
    }

    var settingsAreLost: Bool {
        SettingsFileMark.settingsAreLost(in: folder.deletingLastPathComponent())
    }

    package func settingsAreReadable(_ record: Record) throws {
        let directory = folder.deletingLastPathComponent()
        guard !settingsAreLost else { throw Failure.inUse }
        let config = Self.contents(of: UserSettings.fileName, in: directory)
        let control = Self.contents(of: RecordingControl.fileName, in: directory)
        do {
            if let config { _ = try UserSettings.decode(from: config) }
            if let control { _ = try JSONDecoder().decode(RecordingState.self, from: control) }
        } catch {
            throw Failure.settingsChanged
        }
        do {
            try RecordChoiceFile.finish(in: directory, waitingUpTo: 5)
        } catch StorageError.keyLockFailed(_, EWOULDBLOCK) {
            throw Failure.inUse
        } catch StorageError.lockWaitTimedOut {
            throw Failure.inUse
        } catch {
            throw Failure.choiceNotSaved
        }
        let known = Set(record.settings)
        guard Self.settingNames(in: directory).allSatisfy(known.contains) else {
            throw Failure.settingsChanged
        }
    }

    package func settingsCanBeSaved() throws {
        let probe = folder.deletingLastPathComponent()
            .appendingPathComponent(".way-back-\(UUID().uuidString)")
        let descriptor = open(probe.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.choiceNotSaved }
        defer { unlink(probe.path) }
        let block = [UInt8](repeating: 1, count: 4_096)
        let written = Darwin.write(descriptor, block, block.count)
        let flushed = fsync(descriptor) == 0
        close(descriptor)
        guard written == block.count, flushed else { throw Failure.choiceNotSaved }
    }

    static func settingNames(in directory: URL) -> [String] {
        guard let data = contents(of: RecordingControl.fileName, in: directory),
            let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return fields.keys.filter { !RecordingState.knows($0) }.sorted()
    }

    private static func contents(of file: String, in directory: URL) -> Data? {
        FileManager.default.contents(atPath: directory.appendingPathComponent(file).path)
    }

    package func goBack(
        _ record: Record,
        sawUpdate: Bool,
        beforeSwap: () throws -> Void
    ) throws {
        try mayGoBack(record, sawUpdate: sawUpdate)
        try settingsAreReadable(record)
        guard try seal(copy) == record.code else { throw Failure.changed }
        let app = URL(fileURLWithPath: record.app)
        let parent = app.deletingLastPathComponent()
        let staging = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: parent,
            create: true
        )
        var keepsStaging = false
        defer { if !keepsStaging { try? FileManager.default.removeItem(at: staging) } }
        let restored = staging.appendingPathComponent(app.lastPathComponent, isDirectory: true)
        try clone(copy, restored)
        guard try seal(restored) == record.code else { throw Failure.changed }
        try beforeSwap()
        guard try seal(restored) == record.code else { throw Failure.changed }
        try beforeSwap()
        try mayGoBack(record, sawUpdate: sawUpdate)
        try settingsAreReadable(record)
        let replaces = Self.exists(app)
        let flags = UInt32(replaces ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(restored.path, app.path, flags) == 0 else { throw Failure.unavailable }
        guard (try? seal(app)) == record.code else {
            keepsStaging = renamex_np(app.path, restored.path, flags) != 0
            throw Failure.changed
        }
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if descriptor >= 0 {
            fsync(descriptor)
            close(descriptor)
        }
    }

    package static func facts(of bundle: URL) throws -> (version: String, schema: Int) {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            let version = info["CFBundleVersion"] as? String,
            let schema = info["RecallSchemaVersion"] as? NSNumber,
            CFGetTypeID(schema) != CFBooleanGetTypeID(), schema.intValue > 0
        else { throw Failure.invalidBundle }
        return (version, schema.intValue)
    }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func makeFolder() throws {
        guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw Failure.unavailable }
    }

    private func read<T: Decodable>(_ type: T.Type, from name: String) throws -> T {
        let url = folder.appendingPathComponent(name)
        guard let data = try UpdateLocalFile.read(url, limit: 65_536, ownerOnly: true) else {
            throw Failure.unavailable
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private func write(_ value: some Encodable, to name: String) throws {
        let staging = folder.appendingPathComponent(".\(name)-\(UUID().uuidString)")
        defer { unlink(staging.path) }
        let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: JSONEncoder().encode(value))
        try file.synchronize()
        guard rename(staging.path, folder.appendingPathComponent(name).path) == 0 else {
            throw Failure.unavailable
        }
    }

    static func copy(_ source: URL, _ target: URL) throws {
        if clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }

    static func rule(team: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    static func appRule(team: String) -> String {
        rule(team: team) + " and identifier \"io.github.harsha0912.recall\""
    }

    static func requirement(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
            let requirement
        else { throw Failure.unavailable }
        return requirement
    }

    static func signerRule(anchored: OSStatus, team: String?) throws -> String? {
        switch anchored {
        case errSecCSReqFailed, errSecCSUnsigned: return nil
        case errSecSuccess:
            guard let team, !team.isEmpty,
                team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
            else { throw Failure.unavailable }
            return appRule(team: team)
        default: throw Failure.unavailable
        }
    }

    private static func ownRequirement() throws -> SecRequirement? {
        var own: SecCode?
        var file: SecStaticCode?
        var details: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own else {
            throw Failure.unavailable
        }
        let anchored = SecCodeCheckValidity(own, [], try requirement("anchor apple generic"))
        guard anchored == errSecSuccess else {
            return try signerRule(anchored: anchored, team: nil).map(requirement)
        }
        guard SecCodeCopyStaticCode(own, [], &file) == errSecSuccess, let file,
            SecCodeCopySigningInformation(
                file,
                SecCSFlags(rawValue: kSecCSSigningInformation),
                &details
            ) == errSecSuccess
        else { throw Failure.unavailable }
        let team = (details as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        guard let rule = try signerRule(anchored: anchored, team: team), let team,
            SecCodeCheckValidity(own, [], try requirement(Self.rule(team: team))) == errSecSuccess
        else { throw Failure.unavailable }
        return try requirement(rule)
    }

    static func codeHash(of bundle: URL) throws -> Data {
        try codeHash(of: bundle, meeting: ownRequirement())
    }

    static func codeHash(of bundle: URL, meeting requirement: SecRequirement?) throws -> Data {
        var code: SecStaticCode?
        var details: CFDictionary?
        let flags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
                | kSecCSStrictValidate | SecCSFlags.noNetworkAccess.rawValue
        )
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
            SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
            SecCodeCopySigningInformation(code, [], &details) == errSecSuccess,
            let hash = (details as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { throw Failure.invalidBundle }
        return hash
    }
}
