import CryptoKit
import Foundation
import RecallCore

public struct BackupReceipt: Equatable, Sendable {
    public var madeAt: Date
    public var bytes: Int64
    public var leftovers: [String] = []
    package var finishedBackups: [UUID] = []
    package var settingsHash = Data()
}

public struct HistoryBackup: Sendable {
    package enum Step: String, CaseIterable, Sendable {
        case databaseCloned, journalCloned, nameReserved, indexesRewritten, copyRebuilt
        case copySettled, copyPlaced, copyChecked
        case tablesAdded, tablesSaved, tablesDropped
    }

    public static let partBytes = 64 * 1024 * 1024

    let database: RecallDatabase
    let directory: URL
    let keys: RecoveryKeys
    let lockedKeys: Data
    let store: any BackupStore
    let partBytes: Int
    package var reached: @Sendable (Step) throws -> Void = { _ in }
    package var foundOlder: @Sendable ([UUID]) throws -> Void = { _ in }
    package var freeBytes: @Sendable (URL) -> Int64? = { RecallDatabase.freeSpace(at: $0) }

    public init(
        database: RecallDatabase,
        dataDirectory: URL,
        keys: RecoveryKeys,
        lockedKeys: Data,
        store: any BackupStore,
        partBytes: Int = partBytes
    ) {
        precondition(partBytes > 0)
        self.database = database
        directory = dataDirectory
        self.keys = keys
        self.lockedKeys = lockedKeys
        self.store = store
        self.partBytes = partBytes
    }

    public static func clearLeftovers(in dataDirectory: URL) {
        BackupStaging.clearLeftovers(in: dataDirectory)
    }

    public func run(now: Date = Date()) async throws -> BackupReceipt {
        guard try RecoveryKeys.fingerprint(ofLocked: lockedKeys) == keys.fingerprint else {
            throw HistoryBackupError.keysDoNotMatch
        }
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        if try database.recordedLine() != nil {
            try? await removeUnfinished(through: staging)
            _ = try await sendDeletions(through: staging)
        }
        try await store.requireRoom(for: database.usedBytes())
        let settings = try readSettings()
        var safetyCopy: SafetyCopy?
        if try database.recordedLine() == nil {
            let draft = staging.url("safety-copy")
            safetyCopy = try await OwnThread.run { isCancelled in
                try database.keepSafetyCopy(
                    key: keys.database,
                    now: now,
                    preparedAt: draft,
                    freeBytes: freeBytes,
                    isCancelled: isCancelled,
                    reached: reached
                )
            }
        }
        let names: BackupNames
        let before: [BackupFile]
        let sent: Int
        do {
            (names, before, sent) = try await sendDeletions(
                through: staging,
                safetyCopy: safetyCopy
            )
        } catch {
            if let safetyCopy {
                try? database.removeIfUnused(safetyCopy)
            }
            throw error
        }
        safetyCopy?.removeEarlier()
        let copy = staging.url(RecallDatabase.fileName)
        let schema: Int
        let copied: BackupLine?
        do {
            (schema, copied) = try await OwnThread.run { isCancelled in
                try database.copyForBackup(
                    to: copy,
                    key: keys.database,
                    freeBytes: freeBytes,
                    isCancelled: isCancelled,
                    reached: reached
                )
            }
        } catch {
            _ = try? await sendDeletions(through: staging)
            throw error
        }
        guard let line = copied, line.id == names.line else {
            throw HistoryBackupError.deletedMeanwhile
        }
        if line.deletions > sent {
            guard try await sendDeletions(through: staging).names == names else {
                throw HistoryBackupError.deletedMeanwhile
            }
        }

        let keysName = names.keys(Self.identity(of: lockedKeys))
        if try await !holds(lockedKeys, as: keysName, in: before, staging: staging) {
            try await put(lockedKeys, as: keysName, through: staging)
        }
        let newest = try await newestNumber(in: before, names: names, staging: staging)
        let size = try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try await store.requireRoom(for: Int64(size))
        let id = UUID()
        let number = try database.noteBackupStarted(id, after: newest)
        var manifest = BackupManifest(
            id: id,
            line: line.id,
            number: number,
            madeAt: now,
            schema: schema,
            deletions: line.deletions,
            parts: [],
            settings: settings,
            began: HistoryStart(of: database.fileURL)?.date
        )
        let input = try FileHandle(forReadingFrom: copy)
        defer { try? input.close() }
        while let piece = try EncryptedFileStore.read(upTo: partBytes, from: input) {
            try Task.checkCancellation()
            try await requireNothingDeleted(since: line, staging: staging)
            try await put(
                piece,
                as: names.part(manifest.parts.count, of: id),
                through: staging
            )
            manifest.parts.append(
                .init(bytes: piece.count, sha256: Data(SHA256.hash(data: piece)))
            )
        }
        try await requireNothingDeleted(since: line, staging: staging)
        let sealed = try manifest.sealed(with: keys)
        try database.noteManifestIsNext(id)
        try await put(sealed, as: names.manifest(id), through: staging)

        let after = try await store.list()
        guard holdsEveryPart(of: manifest, names: names, in: after),
            try await holds(sealed, as: names.manifest(id), in: after, staging: staging),
            try await holds(lockedKeys, as: keysName, in: after, staging: staging)
        else { throw HistoryBackupError.incomplete }
        try database.noteBackupFinished(id, covering: line.deletions)
        var receipt = BackupReceipt(madeAt: now, bytes: manifest.databaseBytes)
        receipt.finishedBackups = finishedBackups(in: after)
        receipt.settingsHash = Self.hash(ofSettings: settings)
        receipt.leftovers = try await removeOwnBackups(except: id, names: names, in: after)
        receipt.leftovers += await remove(
            after.map(\.name).filter { names.holds($0, as: .keys) && $0 != keysName }
        )
        if try database.recordedLine()?.deletions != line.deletions {
            _ = try? await sendDeletions(through: staging)
        }
        guard receipt.leftovers.isEmpty,
            try !database.mayHaveBackup(coveringFewerDeletionsThan: line.deletions)
        else { return receipt }
        if line.restoredFrom == nil {
            receipt.leftovers = await remove(
                after.map(\.name).filter { name in
                    guard let sent = names.parseDeletion(name) else { return false }
                    return sent.number <= line.deletions
                }
            )
        }
        try database.forgetDeletions(coveredBy: line)
        return receipt
    }

    public func sendDeletions() async throws {
        guard try database.recordedLine() != nil else { return }
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        guard try database.recordedLine() != nil else { return }
        _ = try await sendDeletions(through: staging)
        guard try !database.hasUnrecordedDeletion() else {
            throw HistoryBackupError.deletionNotRecorded
        }
    }

    public func turnOff(evenIfNotFound: Bool = false) async throws -> Int {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        guard var line = try database.recordedLine() else {
            let files = try await store.list()
            try foundOlder(finishedBackups(in: files))
            return Self.countBackups(in: files)
        }
        try database.requireKey(keys.database)
        var sent: Int?
        let isHere = try line.place == BackupLine.place(of: database.fileURL)
        if line.restoredFrom != nil, try isHere || database.finishedBackups().isEmpty {
            if !isHere {
                let mayBeWhole = try !database.backupsThatMayBeWhole().isEmpty
                _ = try await removeEverything(
                    of: line,
                    evenIfNotFound: evenIfNotFound || !mayBeWhole
                )
            }
            sent = try await sendDeletions(through: staging).sent
            guard let current = try database.recordedLine() else {
                throw HistoryBackupError.deletedMeanwhile
            }
            line = current
        }
        let left = try await removeEverything(of: line, evenIfNotFound: evenIfNotFound)
        while try !database.removeBackupTables(
            ifNothingDeletedAfter: sent,
            dropped: { try reached(.tablesDropped) }
        ) {
            sent = try await sendDeletions(through: staging).sent
        }
        return Self.countBackups(in: left)
    }

    package func removeUnfinished() async throws {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        try await removeUnfinished(through: staging)
    }

    private func removeUnfinished(through staging: BackupStaging) async throws {
        guard try database.recordedLine() != nil else { return }
        let (line, files) = try await ownLine(staging: staging, safetyCopy: nil)
        let names = BackupNames(owner: keys.fingerprint, line: line.id)
        _ = try await newestNumber(in: files, names: names, staging: staging)
    }

    package func turnOffWithoutRemoving(mayStart: () throws -> Void = {}) throws {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        try mayStart()
        guard !database.database.hasDamagedBackupTables, try database.recordedLine() != nil
        else { return }
        try database.requireKey(keys.database)
        try database.removeBackupTables()
    }

    private func removeEverything(
        of line: BackupLine,
        evenIfNotFound: Bool
    ) async throws -> [BackupFile] {
        let wasReachable = (try? await store.requireReachable()) != nil
        let files = try await store.list()
        let lines = Set(files.compactMap { BackupNames(containing: $0.name) })
        var mine = [line.id: Set(try database.startedBackups())]
        var missing = mine
        for file in files {
            guard let names = BackupNames(containing: file.name),
                let id = names.backupID(ofFile: file.name)
            else { continue }
            missing[names.line]?.remove(id)
        }
        if lines.contains(where: { $0.line == line.id }) {
            missing[line.id]?.formIntersection(try database.backupsThatMayBeWhole())
        }
        guard evenIfNotFound || missing.values.allSatisfy(\.isEmpty) else {
            throw HistoryBackupError.backupNotFound
        }
        if try line.place != BackupLine.place(of: database.fileURL) {
            let whole = lines.filter { $0.line == line.id }.flatMap { names in
                files.compactMap { names.backupID(ofManifest: $0.name) }
            }
            mine[line.id]?.subtract(Set(whole).subtracting(try database.finishedBackups()))
        }
        let isMine: (BackupFile) -> Bool = { file in
            guard let names = BackupNames(containing: file.name),
                let id = names.backupID(ofFile: file.name)
            else { return false }
            return mine[names.line]?.contains(id) == true
        }
        guard await remove(files.filter(isMine).map(\.name)).isEmpty else {
            throw HistoryBackupError.cannotRemoveOldFiles
        }
        let rest = try await store.list().map(\.name)
        for names in lines where mine[names.line] != nil {
            let unused = Self.unused(in: names, of: rest)
            guard !unused.contains(where: { names.holds($0, as: .history) }) else { continue }
            guard await remove(unused).isEmpty else {
                throw HistoryBackupError.cannotRemoveOldFiles
            }
        }
        let left = try await store.list()
        if wasReachable || !files.isEmpty { try await store.requireReachable() }
        guard !left.contains(where: isMine) else { throw HistoryBackupError.cannotRemoveOldFiles }
        return left
    }

    public func removeRestoredBackup(knowing known: OtherBackups? = nil) async throws {
        let staging = try BackupStaging(in: directory)
        defer { staging.finish() }
        guard let source = try database.recordedLine()?.restoredFrom else { return }
        guard try database.hasBackupInThisLine() else { throw HistoryBackupError.noOwnBackup }
        let names = BackupNames(owner: keys.fingerprint, line: source.line)
        let files = try await store.list().map(\.name)
        let found = names.otherBackups(in: files, besides: source.backup)
        if let known, !known.covers(found) {
            throw HistoryBackupError.olderBackupGrew(found, afterRemoval: false)
        }
        let history = files.filter { names.holds($0, as: .history) }
        let rest = Self.unused(in: names, of: files.filter { !history.contains($0) })
        guard await remove(history + rest).isEmpty else {
            throw HistoryBackupError.cannotRemoveOldFiles
        }
        let left = try await store.list().map(\.name).filter {
            names.holds($0, as: .history) || names.holds($0, as: .keys)
        }
        guard left.isEmpty else {
            let new = names.otherBackups(in: left, besides: source.backup)
            throw found.covers(new)
                ? HistoryBackupError.cannotRemoveOldFiles
                : HistoryBackupError.olderBackupGrew(new, afterRemoval: true)
        }
        try database.forgetRestoredBackup()
    }

    private static func unused(in names: BackupNames, of files: [String]) -> [String] {
        let stillThere = Set(
            files.compactMap { name in
                BackupNames(containing: name).flatMap { $0.backupID(ofFile: name) }
            }
        )
        return files.filter { name in
            guard name.hasPrefix(names.base) else { return false }
            let source = names.parseDeletion(name)?.restoredFrom
            return source.map(stillThere.contains) != true
        }
    }

    private func otherBackups(in files: [BackupFile]) throws -> [UUID] {
        guard let line = try database.recordedLine() else { return finishedBackups(in: files) }
        let own = Set(try database.startedBackups())
        let source = line.restoredFrom?.line
        return finishedBackups(
            in: files.filter { BackupNames(containing: $0.name)?.line != source }
        ).filter { !own.contains($0) }
    }

    package static func hash(ofSettings settings: Data?) -> Data {
        Data(SHA256.hash(data: settings ?? Data()))
    }

    private func finishedBackups(in files: [BackupFile]) -> [UUID] {
        let owner = BackupNames.owner(keys.fingerprint)
        return files.compactMap { file in
            guard let names = BackupNames(containing: file.name), names.owner == owner else {
                return nil
            }
            return names.backupID(ofManifest: file.name)
        }
    }

    private static func countBackups(in files: [BackupFile]) -> Int {
        Set(
            files.compactMap { file in
                BackupNames(containing: file.name).flatMap { names in
                    names.backupID(ofFile: file.name).map(names.backup)
                }
            }
        ).count
    }

    private func sendDeletions(
        through staging: BackupStaging,
        safetyCopy: SafetyCopy? = nil
    ) async throws -> (names: BackupNames, files: [BackupFile], sent: Int) {
        while true {
            let (line, files) = try await ownLine(staging: staging, safetyCopy: safetyCopy)
            let names = BackupNames(owner: keys.fingerprint, line: line.id)
            let waiting = try database.deletionsWaitingForBackup()
            if try await send(waiting, names: names, files: files, staging: staging) {
                return (names, files, max(line.deletions, waiting.last?.number ?? 0))
            }
            try Task.checkCancellation()
            _ = try database.leaveSharedLine()
        }
    }

    private func send(
        _ deletions: [BackupDeletion],
        names: BackupNames,
        files: [BackupFile],
        staging: BackupStaging
    ) async throws -> Bool {
        let sent = Dictionary(
            files.compactMap { file in names.parseDeletion(file.name).map { ($0.number, file) } },
            uniquingKeysWith: { first, _ in first }
        )
        for deletion in deletions {
            guard deletion.line == names.line else { return false }
            let name = names.deletion(deletion)
            if let file = sent[deletion.number] {
                if let stored = try await open(file, staging: staging) {
                    guard stored.isSame(as: deletion) else { return false }
                    continue
                }
                try await put(deletion.sealed(with: keys), as: name, through: staging)
                if file.name != name { try await store.delete(file.name) }
                continue
            }
            try await put(deletion.sealed(with: keys), as: name, through: staging)
        }
        return true
    }

    private func open(_ file: BackupFile, staging: BackupStaging) async throws
        -> BackupDeletion?
    {
        do {
            let data = try await staging.fetch(
                file,
                from: store,
                limit: BackupDeletion.largestFile
            )
            return try BackupDeletion.open(data, with: keys)
        } catch HistoryBackupError.damaged, HistoryBackupError.deletionsUnreadable {
            return nil
        }
    }

    private func requireNothingDeleted(since line: BackupLine, staging: BackupStaging) async throws
    {
        guard try !database.holdsNothingDeleted(since: line) else { return }
        _ = try? await sendDeletions(through: staging)
        throw HistoryBackupError.deletedMeanwhile
    }

    private func ownLine(
        staging: BackupStaging,
        safetyCopy: SafetyCopy?
    ) async throws -> (line: BackupLine, files: [BackupFile]) {
        let files = try await store.list()
        if let recorded = try database.recordedLine() {
            let names = BackupNames(owner: keys.fingerprint, line: recorded.id)
            let started = Set(try database.startedBackups())
            let mine = try await manifests(
                in: files,
                names: names,
                staging: staging,
                skippingNewer: true
            )
            .filter { started.contains($0.id) }
            _ = try noteNewestComplete(of: mine, names: names, in: files)
        }
        try foundOlder(otherBackups(in: files))
        let line = try database.backupLine(
            mayStart: {
                guard safetyCopy?.isStillThere == true,
                    try BackupRetirement.pending(in: database.database) == nil
                else {
                    throw HistoryBackupError.deletedMeanwhile
                }
            },
            added: { try reached(.tablesAdded) }
        )
        try reached(.tablesSaved)
        guard try database.madeEveryBackup(in: files.map(\.name), owner: keys.fingerprint) else {
            return (try database.leaveSharedLine(), files)
        }
        return (line, files)
    }

    private func readSettings() throws -> Data? {
        let file = directory.appendingPathComponent(UserSettings.fileName)
        var data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            guard !SettingsFileMark.settingsAreLost(in: directory) else {
                throw HistoryBackupError.settingsMissing
            }
            guard SettingsFileMark.hasSettings(in: directory) else { return nil }
            data = try Data(contentsOf: file)
        }
        do {
            _ = try UserSettings.decode(from: data)
                .applied(to: RecallConfig(dataDirectory: directory))
        } catch {
            throw HistoryBackupError.settingsUnreadable
        }
        return data
    }

    private func put(_ data: Data, as name: String, through staging: BackupStaging) async throws {
        let file = try staging.write(data, to: "upload")
        defer { try? FileManager.default.removeItem(at: file) }
        try await store.put(file, as: name)
    }

    private func holds(
        _ data: Data,
        as name: String,
        in files: [BackupFile],
        staging: BackupStaging
    ) async throws -> Bool {
        let file = BackupFile(name: name, bytes: Int64(data.count))
        guard files.contains(file) else { return false }
        return try await staging.fetch(file, from: store, limit: file.bytes) == data
    }

    private func manifests(
        in files: [BackupFile],
        names: BackupNames,
        staging: BackupStaging,
        skippingNewer: Bool = false
    ) async throws -> [BackupManifest] {
        var manifests: [BackupManifest] = []
        for file in files where names.backupID(ofManifest: file.name) != nil {
            do {
                let data = try await staging.fetch(
                    file,
                    from: store,
                    limit: BackupManifest.largestFile
                )
                manifests.append(try BackupManifest.open(data, with: keys))
            } catch HistoryBackupError.damaged {
                continue
            } catch HistoryBackupError.madeByNewerRecall where skippingNewer {
                continue
            }
        }
        return manifests
    }

    private func noteNewestComplete(
        of manifests: [BackupManifest],
        names: BackupNames,
        in files: [BackupFile]
    ) throws -> BackupManifest? {
        let complete = manifests.filter { holdsEveryPart(of: $0, names: names, in: files) }
        let newest = complete.max { $0.number < $1.number }
        if let newest { try database.noteBackupFinished(newest.id, covering: newest.deletions) }
        return newest
    }

    private func newestNumber(
        in files: [BackupFile],
        names: BackupNames,
        staging: BackupStaging
    ) async throws -> Int {
        let manifests = try await manifests(in: files, names: names, staging: staging)
        let best = try noteNewestComplete(of: manifests, names: names, in: files)
        let started = try database.startedBackups()
        let withManifest = Set(files.compactMap { names.backupID(ofManifest: $0.name) })
        let withFiles = Set(files.compactMap { names.backupID(ofFile: $0.name) })
        let kept =
            try best?.id
            ?? started.last(where: withManifest.contains)
            ?? database.finishedBackups().last(where: withFiles.contains)
        guard try await removeOwnBackups(except: kept, names: names, in: files).isEmpty else {
            throw HistoryBackupError.cannotRemoveOldFiles
        }
        return manifests.map(\.number).max() ?? 0
    }

    private func holdsEveryPart(
        of manifest: BackupManifest,
        names: BackupNames,
        in files: [BackupFile]
    ) -> Bool {
        let held = Set(files.filter { $0.name.hasPrefix(names.backup(manifest.id)) })
        return manifest.parts.enumerated().allSatisfy { index, part in
            held.contains(
                BackupFile(name: names.part(index, of: manifest.id), bytes: Int64(part.bytes))
            )
        }
    }

    private func removeOwnBackups(
        except kept: UUID?,
        names: BackupNames,
        in files: [BackupFile]
    ) async throws -> [String] {
        let started = Set(try database.startedBackups())
        let stored = Dictionary(grouping: files.map(\.name)) { name in
            started.first { name.hasPrefix(names.backup($0)) }
        }
        let old = stored.filter { $0.key != nil && $0.key != kept }
        let manifests = old.keys.compactMap { $0.map(names.manifest) }
        let leftovers = await remove(Array(Set(old.values.joined()).union(manifests)))
        if leftovers.isEmpty {
            let seen = Set(stored.keys.compactMap { $0 })
            let whole = Set(try database.backupsThatMayBeWhole())
            let isInSight = !whole.isEmpty && whole.isSubset(of: seen)
            let gone = Set(old.keys.compactMap { $0 })
                .union(isInSight ? started.subtracting(seen) : [])
            try database.forgetBackups(except: started.subtracting(gone))
        }
        return leftovers
    }

    private func remove(_ names: [String]) async -> [String] {
        let manifests = names.filter { $0.hasSuffix("/" + BackupNames.manifestName) }
        var leftovers: [String] = []
        for name in manifests + names.filter({ !manifests.contains($0) }) {
            do {
                try await store.delete(name)
            } catch {
                leftovers.append(name)
            }
        }
        return leftovers
    }

    private static func identity(of data: Data) -> UUID {
        let bytes = Array(SHA256.hash(data: data).prefix(16))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
