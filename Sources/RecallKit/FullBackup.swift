import Foundation
import RecallCore
import RecallDrive
import RecallStorage

public enum FullBackupError: Error, Equatable, Sendable, CustomStringConvertible {
    case off
    case alreadyOn
    case turningOff
    case otherAccount
    case restoredFromElsewhere
    case notBackedUpYet
    case unreadableSettings
    case driveNearlyFull(needed: Int64, free: Int64)
    case onlyOnDrive(Int)
    case oldMacHoldsMore(OlderBackupExtras)

    public var description: String {
        switch self {
        case .off: "The full backup is off."
        case .alreadyOn: "The full backup is already on."
        case .turningOff: "Recall is still turning off the last backup."
        case .otherAccount:
            "The full backup is in another Google account. Sign in to that one again."
        case .restoredFromElsewhere:
            "This history was restored from a backup that is not in this Google account. Sign in "
                + "to the account it came from, or leave that backup behind."
        case .unreadableSettings:
            "Recall can't read its backup settings. In Settings → Storage, turn Back Up Everything "
                + "off, then on again."
        case .notBackedUpYet: "Wait until this Mac has finished a backup of its own."
        case .driveNearlyFull(let needed, let free):
            "Google Drive needs \(Bytes.text(needed)) free for the full backup "
                + "and has \(Bytes.text(free))."
        case .onlyOnDrive(1):
            "1 recording is on Google Drive and not on this Mac. If you turn the backup off, "
                + "Recall can't play it any more."
        case .onlyOnDrive(let count):
            "\(count) recordings are on Google Drive and not on this Mac. If you turn the backup "
                + "off, Recall can't play them any more."
        case .oldMacHoldsMore(let extras): extras.question
        }
    }
}

extension FullBackupError {
    package var isAQuestion: Bool {
        switch self {
        case .onlyOnDrive, .oldMacHoldsMore: true
        default: false
        }
    }
}

public struct FullBackup: Sendable {
    public typealias Connect = @Sendable () async -> DriveClient

    let database: RecallDatabase
    let dataDirectory: URL
    let keys: RecoveryKeys
    let connect: Connect
    var busyTries = 120
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var timeSince: @Sendable (ContinuousClock.Instant) -> Duration = { $0.duration(to: .now) }

    public init(
        database: RecallDatabase,
        dataDirectory: URL,
        keys: RecoveryKeys,
        connect: @escaping Connect
    ) {
        self.database = database
        self.dataDirectory = dataDirectory
        self.keys = keys
        self.connect = connect
    }

    public func turnOn(
        code: RecoveryCode,
        now: Date = Date(),
        leavingOldBackup: Bool = false
    ) async throws {
        guard !FullBackupState.isUnreadable(in: dataDirectory) else {
            throw FullBackupError.unreadableSettings
        }
        let account = try await connect().account().id
        let locked = try keys.locked(with: code)
        try FullBackupState.change(in: dataDirectory) { state in
            if let state {
                throw state.isTurningOff ? FullBackupError.turningOff : .alreadyOn
            }
            if let backup = try database.restoredBackup(),
                RestoredBackup.load(in: dataDirectory)?.isFrom(account, backup) != true
            {
                guard leavingOldBackup else { throw FullBackupError.restoredFromElsewhere }
                try BackupLeft.mark(in: dataDirectory)
                try database.forgetRestoredBackup()
            }
            state = FullBackupState(account: account, lockedKeys: locked, turnedOnAt: now)
        }
    }

    public static func askForBackup(in dataDirectory: URL) throws {
        try FullBackupState.change(in: dataDirectory) { state in
            state?.isAskedFor = true
            state?.failedAt = nil
        }
    }

    public func isDue(now: Date = Date()) throws -> Bool {
        guard let state = try FullBackupState.noticingDatesAhead(in: dataDirectory, now: now)
        else { return false }
        let config = dataDirectory.appendingPathComponent(UserSettings.fileName)
        let settings = HistoryBackup.hash(ofSettings: try? Data(contentsOf: config))
        return state.isDue(
            now: now,
            hasChanges: try settings != state.settingsHash
                || database.hasDeletionsNewerThanLastBackup()
        )
    }

    @discardableResult
    public func run(now: Date = Date()) async throws -> BackupReceipt {
        let state = try activeState()
        let started = ContinuousClock.now
        try? change(state) { $0.noteTry(at: now) }
        do {
            do {
                try RecordChoiceFile.finish(in: dataDirectory)
            } catch is UserSettingsError {
                throw HistoryBackupError.settingsUnreadable
            }
            let store = store(state, try await signIn(as: state))
            let history = backup(state, store)
            let newestDeletion = try? database.newestDeletionWaiting()
            let clips = try? Self.clipsWithoutWords(
                in: database,
                media: MediaFolder(dataDirectory: dataDirectory)
            )
            let receipt = try await run(history, now: now)
            let listed = await store.lastListed()
            let files = try? history.filesOfLastBackup(in: listed)
            let line = try? database.currentBackupLine()?.id
            try change(state) { state in
                state.lastFinishedAt = now
                state.lastDoneAt = now.addingTimeInterval(timeSince(started) / .seconds(1))
                state.tryingSince = nil
                if state.recordingsThroughLine != line { state.recordingsThrough = nil }
                state.trustDatesAgain()
                state.settingsHash = receipt.settingsHash
                state.failedAt = nil
                state.failures = nil
                state.problem = nil
                state.problemIsRetried = nil
                state.stop = nil
                state.isAskedFor = nil
                let older = state.olderBackups?.filter(receipt.finishedBackups.contains)
                state.olderBackups = older?.isEmpty == true ? nil : older
                state.missingSince = nil
                state.clipsWithoutWords = clips
                state.lastFiles = files.map { files in
                    Dictionary(
                        files.map { ($0.name, $0.bytes) },
                        uniquingKeysWith: { first, _ in first }
                    )
                }
                state.sentDeletion = newestDeletion ?? state.sentDeletion
                state.deletionProblem = nil
                state.deletionProblemIsRetried = nil
            }
            await noteRoom(in: store, for: state)
            return receipt
        } catch {
            let isOnlyLate = error as? HistoryBackupError == .deletedMeanwhile
            try? change(state) { state in
                state.failedAt = isOnlyLate ? nil : now
                if !Self.isInterruption(error) { state.failures = (state.failures ?? 0) + 1 }
                state.problem = Self.plainText(error)
                state.problemIsRetried = Self.isRetried(error)
                state.stop = BackupStop(error)
                if error as? HistoryBackupError == .settingsMissing { state.settingsHash = nil }
                if Self.isFull(error) { state.driveIsNearlyFull = true }
            }
            throw error
        }
    }

    private func run(_ backup: HistoryBackup, now: Date) async throws -> BackupReceipt {
        do {
            return try await backup.run(now: now)
        } catch {
            if Self.isFull(error) { try? await backup.removeUnfinished() }
            throw error
        }
    }

    func change(
        _ started: FullBackupState,
        _ body: (inout FullBackupState) -> Void
    ) throws {
        try FullBackupState.change(in: dataDirectory) { state in
            guard var changed = state, changed.id == started.id else { return }
            body(&changed)
            state = changed
        }
    }

    public func tryAgainSoon() throws {
        guard let state = try FullBackupState.load(in: dataDirectory) else { return }
        try change(state) { state in
            state.failedAt = nil
            state.failures = nil
        }
    }

    static func isInterruption(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError, HistoryBackupError.deletedMeanwhile,
            HistoryBackupError.deletionUnfinished, HistoryBackupError.anotherIsRunning,
            HistoryBackupError.settingsMissing,
            FullBackupError.off, FullBackupError.turningOff:
            true
        default: false
        }
    }

    private static func isFull(_ error: any Error) -> Bool {
        switch error {
        case DriveError.driveFull, FullBackupError.driveNearlyFull: true
        default: false
        }
    }

    static func isRetried(_ error: any Error) -> Bool {
        switch error {
        case is FullBackupError: isFull(error)
        case is RecoveryKeysError, is DecodingError, DriveError.signedOut,
            DriveError.accountChanged, HistoryBackupError.settingsUnreadable,
            HistoryBackupError.keysDoNotMatch, HistoryBackupError.diskCannotClone,
            HistoryBackupError.madeByNewerRecall, HistoryBackupError.tablesDamaged:
            false
        default: true
        }
    }

    public static func plainText(_ error: any Error) -> String {
        switch error {
        case let error as FullBackupError: error.description
        case DriveError.uploadMismatch:
            "A copy on Google Drive didn't match the file on this Mac. Recall will send it again."
        case DriveError.downloadMismatch:
            "A download from Google Drive didn't match the copy there. Recall will try again."
        case DriveError.badAddress: "Recall could not build a Google Drive address."
        case let error as DriveError: error.description
        case let error as HistoryBackupError: error.description
        case let error as RecoveryKeysError: error.description
        case is URLError: "Recall could not reach Google Drive."
        default: "Recall could not finish. Something went wrong on this Mac."
        }
    }

    public func sendDeletions() async throws {
        guard let state = try FullBackupState.load(in: dataDirectory), !state.isTurningOff,
            try database.hasDeletionsWaitingForBackup()
        else { return }
        let newest = try database.newestDeletionWaiting()
        do {
            let drive = try await signIn(as: state)
            try await backup(state, store(state, drive)).sendDeletions()
            try noteSentDeletion(newest, for: state)
        } catch HistoryBackupError.deletionNotRecorded {
            try noteSentDeletion(newest, for: state)
            throw HistoryBackupError.deletionNotRecorded
        } catch {
            noteUnsentDeletion(error, for: state)
            throw error
        }
    }

    private func noteSentDeletion(_ newest: String?, for state: FullBackupState) throws {
        try change(state) { state in
            state.sentDeletion = newest ?? state.sentDeletion
            state.deletionProblem = nil
            state.deletionProblemIsRetried = nil
        }
    }

    private func noteUnsentDeletion(_ error: any Error, for state: FullBackupState) {
        switch error {
        case HistoryBackupError.anotherIsRunning, FullBackupError.off, FullBackupError.turningOff,
            is CancellationError:
            return
        default: break
        }
        let problem = Self.plainText(error)
        let isRetried = Self.isRetried(error)
        guard state.deletionProblem != problem || state.deletionProblemIsRetried != isRetried
        else { return }
        try? change(state) { state in
            state.deletionProblem = problem
            state.deletionProblemIsRetried = isRetried
        }
    }

    @discardableResult
    public func startOverIfIncomplete(now: Date = Date()) async throws -> Bool {
        guard let seen = try FullBackupState.load(in: dataDirectory), !seen.isTurningOff,
            let files = seen.lastFiles
        else { return false }
        let listed = try await store(seen, try await signIn(as: seen)).list()
        let stored = Dictionary(
            listed.map { ($0.name, $0.bytes) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !files.allSatisfy({ stored[$0.key] == $0.value }) else { return false }
        return try FullBackupState.change(in: dataDirectory) { state in
            guard var changed = state, changed.id == seen.id, !changed.isTurningOff,
                changed.lastFiles == files
            else { return false }
            changed.lastFiles = nil
            changed.lastFinishedAt = nil
            changed.lastDoneAt = nil
            changed.datesClearedAt = nil
            changed.missingSince = now
            changed.clipsWithoutWords = nil
            changed.failedAt = nil
            changed.failures = nil
            changed.sentDeletion = nil
            state = changed
            return true
        }
    }

    public func turnOff(
        evenIfNotFound: Bool = false,
        evenIfOnlyOnDrive: Bool = false,
        foundOlder: @Sendable (Int) -> Void = { _ in },
        foundRecordings: @Sendable (Int) -> Void = { _ in }
    ) async throws -> Int {
        if !evenIfOnlyOnDrive { try await requireNothingOnlyOnDrive() }
        guard let state = try startTurningOff() else { return 0 }
        guard !state.leavesCopy else {
            try await turnOffWithoutRemoving()
            return 0
        }
        do {
            return try await removeBackup(
                as: state,
                evenIfNotFound: evenIfNotFound,
                foundOlder: foundOlder,
                foundRecordings: foundRecordings
            )
        } catch {
            noteFailedRemoval(error, for: state)
            throw error
        }
    }

    private func noteFailedRemoval(_ error: any Error, for state: FullBackupState) {
        guard !Self.isInterruption(error) else { return }
        try? change(state) { state in
            state.problem = Self.plainText(error)
            state.problemIsRetried = Self.isRetried(error)
            state.stop = BackupStop(error)
        }
    }

    private func removeBackup(
        as state: FullBackupState,
        evenIfNotFound: Bool,
        foundOlder: @Sendable (Int) -> Void,
        foundRecordings: @Sendable (Int) -> Void
    ) async throws -> Int {
        var state = state
        if let line = try database.currentBackupLine()?.id, state.recordingsLine == nil {
            state.recordingsLine = line
            try change(state) { $0.recordingsLine = line }
        }
        let drive = try await signIn(as: state, retries: false)
        if try evenIfNotFound || database.restoredBackup() != nil {
            try BackupLeft.mark(in: dataDirectory)
        }
        let backup = backup(state, store(state, drive, isTurningOff: true))
        let lock = try await recordingsLock()
        defer { lock.release() }
        _ = try await removeOwnRecordings(as: state, from: drive)
        let left = try await onceTheRunningBackupStops {
            try await backup.turnOff(evenIfNotFound: evenIfNotFound)
        }
        let others = try await removeOwnRecordings(as: state, from: drive)
        let older = try FullBackupState.load(in: dataDirectory)?.olderBackups?.count ?? 0
        if left > 0, older > 0 { try BackupLeft.mark(in: dataDirectory) }
        try finishTurningOff(state, leavingCopy: false)
        if left > 0, older > 0 { foundOlder(min(older, left)) }
        if others > 0 { foundRecordings(others) }
        return left
    }

    public func turnOffWithoutRemoving() async throws {
        guard let state = try startTurningOff(leavingCopy: true) else { return }
        do {
            try BackupLeft.mark(in: dataDirectory)
            let backup = backup(state, store(state, await connect(), isTurningOff: true))
            try await onceTheRunningBackupStops {
                try backup.turnOffWithoutRemoving {
                    try requireUnchanged(state, isTurningOff: true, leavingCopy: true)
                    try BackupLeft.mark(in: dataDirectory)
                }
            }
            try finishTurningOff(state, leavingCopy: true)
        } catch {
            noteFailedRemoval(error, for: state)
            throw error
        }
    }

    public func turnOffUnreadable() async throws {
        let store = DriveBackupStore(drive: await connect(), account: "")
        let backup = HistoryBackup(
            database: database,
            dataDirectory: dataDirectory,
            keys: keys,
            lockedKeys: Data(),
            store: store
        )
        try await onceTheRunningBackupStops {
            try backup.turnOffWithoutRemoving {
                guard FullBackupState.isUnreadable(in: dataDirectory) else {
                    throw FullBackupError.alreadyOn
                }
                try BackupLeft.mark(in: dataDirectory)
            }
        }
        try FullBackupState.removeUnreadable(in: dataDirectory)
    }

    private func startTurningOff(leavingCopy: Bool = false) throws -> FullBackupState? {
        if leavingCopy, let id = try FullBackupState.load(in: dataDirectory)?.id {
            FullBackupState.chooseToLeaveCopy(of: id)
        }
        return try FullBackupState.change(in: dataDirectory) { state in
            let isNew = state?.isTurningOff == false
            if isNew {
                state?.recordingsLine = try? database.currentBackupLine()?.id
                if !leavingCopy, let id = state?.id { FullBackupState.forgetUnsavedChoice(of: id) }
            }
            if isNew || leavingCopy && state?.isLeavingCopy != true {
                state?.problem = nil
                state?.problemIsRetried = nil
                state?.stop = nil
                state?.recordingsProblem = nil
                state?.recordingsStop = nil
            }
            state?.isTurningOff = true
            if leavingCopy, let id = state?.id {
                FullBackupState.chooseToLeaveCopy(of: id)
                state?.isLeavingCopy = true
            }
            return state
        }
    }

    private func finishTurningOff(_ started: FullBackupState, leavingCopy: Bool) throws {
        try FullBackupState.change(in: dataDirectory) { state in
            if state?.id == started.id, state?.leavesCopy == leavingCopy { state = nil }
        }
    }

    func recordingsLock() async throws -> HeldLock {
        try await onceTheRunningBackupStops {
            guard let lock = try ProcessLock.recordings.take(in: dataDirectory) else {
                throw HistoryBackupError.anotherIsRunning
            }
            return lock
        }
    }

    func onceTheRunningBackupStops<Value>(_ work: () async throws -> Value) async throws
        -> Value
    {
        for _ in 0..<busyTries {
            do {
                return try await work()
            } catch HistoryBackupError.anotherIsRunning {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        return try await work()
    }

    func activeState() throws -> FullBackupState {
        guard let state = try FullBackupState.load(in: dataDirectory) else {
            throw FullBackupError.off
        }
        guard !state.isTurningOff else { throw FullBackupError.turningOff }
        return state
    }

    private func noteRoom(in store: DriveBackupStore, for state: FullBackupState) async {
        do {
            let free = try await store.freeBytes()
            try change(state) { state in
                state.driveIsNearlyFull = free.map { $0 < databaseBytes() * 2 } ?? false
            }
        } catch {
            return
        }
    }

    func signIn(as state: FullBackupState, retries: Bool = true) async throws
        -> DriveClient
    {
        let drive = await connect()
        let account = try await retries ? self.account(in: drive) : drive.account()
        guard account.id == state.account else { throw FullBackupError.otherAccount }
        return drive
    }

    private func account(in drive: DriveClient) async throws -> DriveAccount {
        for wait in DriveBackupStore.waits {
            do {
                return try await drive.account()
            } catch  where DriveBackupStore.isPassing(error) {
                try Task.checkCancellation()
                try await sleep(wait)
            }
        }
        return try await drive.account()
    }

    func store(
        _ state: FullBackupState,
        _ drive: DriveClient,
        isTurningOff: Bool = false,
        prefix: String = DriveBackupStore.prefix
    ) -> DriveBackupStore {
        DriveBackupStore(
            drive: drive,
            account: state.account,
            prefix: prefix,
            mayContinue: { try requireUnchanged(state, isTurningOff: isTurningOff) },
            sleep: sleep
        )
    }

    func requireUnchanged(
        _ started: FullBackupState,
        isTurningOff: Bool,
        leavingCopy: Bool = false
    ) throws {
        guard let now = try FullBackupState.load(in: dataDirectory), now.id == started.id else {
            throw FullBackupError.off
        }
        guard now.isTurningOff == isTurningOff, now.leavesCopy == leavingCopy else {
            throw FullBackupError.turningOff
        }
    }

    func backup(_ state: FullBackupState, _ store: DriveBackupStore) -> HistoryBackup {
        var backup = HistoryBackup(
            database: database,
            dataDirectory: dataDirectory,
            keys: keys,
            lockedKeys: state.lockedKeys,
            store: store
        )
        backup.foundOlder = { found in
            let older = found.isEmpty ? nil : found.sorted { $0.uuidString < $1.uuidString }
            guard try FullBackupState.load(in: dataDirectory)?.olderBackups != older else { return }
            try change(state) { $0.olderBackups = older }
        }
        return backup
    }

    func databaseBytes() -> Int64 { database.storedBytes() }
}

public struct FullRestore: Sendable {
    let dataDirectory: URL
    let keyStore: any KeyStore & Sendable
    let connect: FullBackup.Connect
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var reached: @Sendable (HistoryRestore.Step) throws -> Void = { _ in }

    public init(
        dataDirectory: URL,
        keyStore: any KeyStore & Sendable,
        connect: @escaping FullBackup.Connect
    ) {
        self.dataDirectory = dataDirectory
        self.keyStore = keyStore
        self.connect = connect
    }

    public func choices(code: RecoveryCode) async throws -> [BackupChoice] {
        try await restore().choices(code: code)
    }

    public func run(code: RecoveryCode, choosing choice: UUID? = nil) async throws
        -> RestoredHistory
    {
        let restored = try await restore().run(code: code, choosing: choice)
        if restored.madeAt != nil, var source = RestoredBackup.load(in: dataDirectory) {
            source.restoredAt = Date()
            try? source.save(in: dataDirectory)
        }
        return restored
    }

    public func countNotPlaying() async -> Int? {
        do {
            guard
                let database = try RecallDatabase.openExisting(
                    in: dataDirectory,
                    keyStore: keyStore
                )
            else { return nil }
            return try await FullBackup(
                database: database,
                dataDirectory: dataDirectory,
                keys: try RecoveryKeys(from: keyStore),
                connect: connect
            ).countNotPlaying()
        } catch {
            return nil
        }
    }

    public func countWithoutWords() -> Int? {
        do {
            return try RecallDatabase.openExisting(in: dataDirectory, keyStore: keyStore)
                .map { try FullBackup.clipsWithoutWords(in: $0) }
        } catch {
            return nil
        }
    }

    private func restore() async throws -> HistoryRestore {
        let drive = await connect()
        let account = try await drive.account().id
        let store = DriveBackupStore(drive: drive, account: account, sleep: sleep)
        var restore = HistoryRestore(
            store: store,
            dataDirectory: dataDirectory,
            keyStore: keyStore
        )
        restore.reached = reached
        restore.placing = { [dataDirectory] _, backup, place in
            try RestoredBackup(account: account, backup: backup, restoredAt: Date())
                .save(in: dataDirectory)
            if store.hasOldArchive { try DriveCopiesLeft.mark(in: dataDirectory) }
            if FullBackupState.exists(in: dataDirectory) { try BackupLeft.mark(in: dataDirectory) }
            try FullBackupState.forget(in: dataDirectory)
            try CleanupDates.forget(in: dataDirectory)
            try place()
        }
        return restore
    }
}
