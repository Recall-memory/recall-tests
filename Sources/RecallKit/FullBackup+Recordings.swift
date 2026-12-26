import Foundation
import RecallDrive
import RecallStorage

public struct RecordingsReport: Equatable, Sendable {
    public var uploaded = 0
    public var removed = 0
    public var count = RecordingsCount()
    public var problem: String?
    package var stop: BackupStop?

    public init() {}

    mutating func fail(_ error: any Error) {
        problem = FullBackup.plainText(error)
        stop = BackupStop(error)
    }
}

extension FullBackup {
    @discardableResult
    public func copyRecordings(
        finishedBefore cutoff: Date,
        limit: Int = 500,
        counted: @Sendable (RecordingsCount) -> Void = { _ in }
    ) async throws -> RecordingsReport {
        let state = try activeState()
        guard let lock = try ProcessLock.recordings.take(in: dataDirectory) else {
            throw HistoryBackupError.anotherIsRunning
        }
        defer { lock.release() }
        clearCopies()
        defer { clearCopies() }
        do {
            let (report, line) = try await copyRecordings(
                as: state,
                finishedBefore: cutoff,
                limit: limit,
                counted: counted
            )
            try change(state) { state in
                guard let line else {
                    state.recordingsThrough = nil
                    state.recordingsProblem = nil
                    state.recordingsStop = nil
                    return
                }
                state.recordingsProblem = report.problem
                state.recordingsMissing = report.count.missing == 0 ? nil : report.count.missing
                state.recordingsStop = report.stop
                guard report.problem == nil, report.count.waiting == 0 else { return }
                state.recordingsThrough = cutoff
                state.recordingsThroughLine = line
                state.trustDatesAgain()
            }
            return report
        } catch {
            if !Self.isInterruption(error) {
                try? change(state) { state in
                    state.recordingsProblem = Self.plainText(error)
                    state.recordingsStop = BackupStop(error)
                }
            }
            throw error
        }
    }

    private func copyRecordings(
        as state: FullBackupState,
        finishedBefore cutoff: Date,
        limit: Int,
        counted: @Sendable (RecordingsCount) -> Void
    ) async throws -> (RecordingsReport, line: UUID?) {
        let store = store(state, try await signIn(as: state), prefix: "")
        let files = try await store.files()
        let stored = StoredRecordings(files, owner: owner)
        let madeAhead = cutoff.addingTimeInterval(FullBackupState.clockSlack)
        let finished = try database.finishedRecordings(before: .distantFuture)
            .filter { $0.endedAt < cutoff || $0.endedAt > madeAhead }
        guard try database.hasBackupInThisLine(), let line = try database.currentBackupLine()?.id
        else {
            if state.lastFinishedAt != nil { try change(state) { $0.isAskedFor = true } }
            return (waiting(for: finished), nil)
        }
        guard try database.madeEveryBackup(in: files.map(\.name), owner: keys.fingerprint) else {
            try change(state) { $0.isAskedFor = true }
            return (waiting(for: finished), nil)
        }
        let kept = try database.mediaFilePaths()
        guard try database.currentBackupLine()?.id == line else {
            throw HistoryBackupError.deletedMeanwhile
        }
        var report = RecordingsReport()
        let gone = stored.names(of: line).filter { !kept.contains($0.file) }
        let removal = await SideBySide.run(gone) { try await store.delete($0.text) }
        try Task.checkCancellation()
        report.removed = removal.done
        if let error = removal.error { report.fail(error) }

        let mayRead = { @Sendable in try requireUnchanged(state, isTurningOff: false) }
        let plan = try await OwnThread.run { isCancelled in
            try self.plan(for: finished.reversed(), stored: stored, line: line, limit: limit) {
                if isCancelled() { throw CancellationError() }
                try mayRead()
            }
        }
        counted(
            RecordingsCount(
                waiting: plan.work.count + plan.unchecked + unsavedRecordings,
                missing: plan.missing
            )
        )
        if let oldest = plan.oldestWaiting {
            try change(state) { state in
                state.recordingsThrough = state.recordingsThrough.map { min($0, oldest) }
            }
        }
        var work = removal.hasStopped ? [] : Array(plan.work.prefix(limit))
        if let short = try await leaveRoom(in: store, for: &work) {
            report.fail(short)
        }
        let copying = await SideBySide.run(work) { try await send($0, to: line, through: store) }
        try Task.checkCancellation()
        report.uploaded = copying.done
        if let error = copying.error { report.fail(error) }
        if !removal.hasStopped, !copying.hasStopped {
            let extra = await SideBySide.run(plan.settled) { name in
                if await store.hasSeveral(name) { try await store.keepNewest(name) }
            }
            try Task.checkCancellation()
            if let error = extra.error { report.fail(error) }
        }
        report.count.waiting =
            plan.work.count - copying.done + plan.unchecked + unsavedRecordings
        report.count.missing = plan.missing
        return (report, line)
    }

    private func waiting(for finished: [SavedRecording]) -> RecordingsReport {
        var report = RecordingsReport()
        report.count.waiting = finished.count { isOnThisMac($0.file) } + unsavedRecordings
        return report
    }

    private func plan(
        for recordings: [SavedRecording],
        stored: StoredRecordings,
        line: UUID,
        limit: Int,
        mayRead: () throws -> Void
    ) throws -> RecordingPlan {
        let media = MediaFolder(dataDirectory: dataDirectory)
        let neverSent = try database.video.filesWithoutFrames()
        var plan = RecordingPlan()
        var reads = 0
        for recording in recordings {
            let file = recording.file
            let own = stored.wholeCopy(of: recording, in: line)
            guard file.hasSuffix(".enc"), let bytes = wholeSize(of: recording) else {
                if own != nil { continue }
                if let other = stored.copyToTake(of: recording, for: line) {
                    plan.wait(for: recording, with: .copy(file, other))
                } else if !neverSent.contains(file) || isOnThisMac(file) {
                    plan.missing += 1
                }
                continue
            }
            let url = try media.url(for: file)
            if let own, own.size == bytes {
                var checksum = try? SavedChecksum.read(for: url)
                if checksum == nil {
                    guard reads < limit else {
                        plan.unchecked += 1
                        continue
                    }
                    reads += 1
                    try mayRead()
                    checksum = try? SavedChecksum.compute(for: url)
                }
                if let checksum, checksum == own.md5Checksum {
                    plan.settled.append(own.name)
                    continue
                }
            }
            plan.wait(for: recording, with: .upload(file, url, bytes: bytes))
        }
        return plan
    }

    private func leaveRoom(in store: DriveBackupStore, for work: inout [RecordingWork])
        async throws -> FullBackupError?
    {
        guard !work.isEmpty, let free = try await store.freeBytes() else { return nil }
        let reserve = databaseBytes() * 2
        let needed = work.reduce(reserve) { $0 + $1.bytes }
        guard needed > free else { return nil }
        var used = reserve
        work = Array(
            work.prefix { item in
                used += item.bytes
                return used <= free
            }
        )
        return .driveNearlyFull(needed: needed, free: free)
    }

    private func send(_ work: RecordingWork, to line: UUID, through store: DriveBackupStore)
        async throws
    {
        let name = RecordingName(owner: owner, line: line, file: work.file).text
        do {
            switch work {
            case .upload(_, let url, let bytes):
                let stamp = try SavedChecksum.stamp(of: url)
                let saved = try await store.save(url, as: name, holding: bytes)
                if let checksum = saved.md5Checksum {
                    SavedChecksum.save(checksum, for: url, stampedBefore: stamp)
                }
            case .copy(_, let other):
                do {
                    _ = try await store.save(copyOf: other, as: name)
                } catch DriveError.copyRefused {
                    try await sendAgain(other, as: name, through: store)
                }
            }
        } catch is CocoaError where (try? database.isMediaSaved(work.file)) == false {
            return
        } catch is POSIXError where (try? database.isMediaSaved(work.file)) == false {
            return
        }
        if try !database.isMediaSaved(work.file) { try await store.delete(name) }
    }

    private func sendAgain(
        _ copy: DriveFile,
        as name: String,
        through store: DriveBackupStore
    ) async throws {
        let needed = RecallDatabase.spaceLeftFree + (copy.size ?? 0)
        if let free = RecallDatabase.freeSpace(at: dataDirectory), free < needed {
            throw HistoryBackupError.notEnoughSpace(needed: needed, available: free)
        }
        try FileManager.default.createDirectory(
            at: copiesFolder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let file = copiesFolder.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await store.download(copy, to: file)
        _ = try await store.save(file, as: name, holding: copy.size ?? 0)
    }

    private var copiesFolder: URL {
        dataDirectory.appendingPathComponent(BackupSpace.recordingCopies, isDirectory: true)
    }

    private func clearCopies() { try? FileManager.default.removeItem(at: copiesFolder) }

    public func hasOldMacsBackup() throws -> Bool { try database.restoredBackup() != nil }

    public func removeOldMacsBackup(agreedTo agreed: OlderBackupExtras = OlderBackupExtras())
        async throws
    {
        let lock = try await recordingsLock()
        defer { lock.release() }
        let state = try activeState()
        clearCopies()
        defer { clearCopies() }
        guard let line = try database.currentBackupLine(), let source = line.source else { return }
        guard try database.hasBackupInThisLine() else { throw FullBackupError.notBackedUpYet }
        let store = store(state, try await signIn(as: state), prefix: "")
        let files = try await store.files()
        let sizes = Dictionary(
            files.map { ($0.name, $0.size) },
            uniquingKeysWith: { first, _ in first }
        )
        guard state.lastFinishedAt != nil, let own = state.lastFiles,
            own.allSatisfy({ sizes[$0.key] == $0.value })
        else { throw FullBackupError.notBackedUpYet }
        let stored = StoredRecordings(files, owner: owner)
        let recordings = Dictionary(
            try database.finishedRecordings(before: .distantFuture).map { ($0.file, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let restored = try restoredManifests(in: files) else { return }
        let made = files.first { $0.name == restored.manifest }?.createdTime ?? ""
        var found = OlderBackupExtras(others: restored.others)
        let names = stored.names(of: source)
        for name in names where recordings[name.file] == nil {
            guard let copy = stored.copy(of: name.file, in: source),
                copy.createdTime ?? "" > made
            else { continue }
            found.recordings[name.file] = copy.id
        }
        guard agreed.covers(found) else { throw FullBackupError.oldMacHoldsMore(found) }
        let removal = await SideBySide.run(names) { name in
            if let recording = recordings[name.file], wholeSize(of: recording) == nil,
                stored.wholeCopy(of: recording, in: line.id) == nil,
                let old = stored.copyToTake(of: recording, for: line.id, from: source)
            {
                try await send(.copy(name.file, old), to: line.id, through: store)
            }
            try await store.delete(name.text)
        }
        try Task.checkCancellation()
        if let error = removal.error { throw error }
        let now = try await store.files()
        let left = StoredRecordings(now, owner: owner)
        var since = OlderBackupExtras(
            others: try restoredManifests(in: now)?.others ?? OtherBackups(),
            removed: names.count
        )
        for name in left.names(of: source) {
            guard let copy = left.copy(of: name.file, in: source),
                copy.id != stored.copy(of: name.file, in: source)?.id
            else { continue }
            if recordings[name.file] == nil {
                since.recordings[name.file] = copy.id
            } else {
                since.sentAgain[name.file] = copy.id
            }
        }
        guard since.recordings.isEmpty, since.sentAgain.isEmpty, agreed.covers(since) else {
            throw FullBackupError.oldMacHoldsMore(since)
        }
        let history = self.store(state, try await signIn(as: state))
        do {
            try await onceTheRunningBackupStops {
                try await backup(state, history)
                    .removeRestoredBackup(knowing: agreed.others)
            }
        } catch HistoryBackupError.olderBackupGrew(let others, let afterRemoval) {
            since.others = others
            since.hasRemovedTheRest = afterRemoval
            throw FullBackupError.oldMacHoldsMore(since)
        }
    }

    private func restoredManifests(in files: [DriveFile]) throws
        -> (manifest: String, others: OtherBackups)?
    {
        try database.restoredManifests(in: files.map(\.name), owner: keys.fingerprint)
    }

    func requireNothingOnlyOnDrive() async throws {
        guard let state = try FullBackupState.load(in: dataDirectory), !state.isTurningOff else {
            return
        }
        let absent = try database.finishedRecordings(before: .distantFuture)
            .filter { wholeSize(of: $0) == nil }
            .map(\.file)
        guard !absent.isEmpty else { return }
        let store = store(
            state,
            try await signIn(as: state, retries: false),
            prefix: RecordingName.root
        )
        let stored = StoredRecordings(try await store.files(), owner: owner)
        let count = absent.count { stored.copy(of: $0, preferring: nil) != nil }
        guard count == 0 else { throw FullBackupError.onlyOnDrive(count) }
    }

    func removeOwnRecordings(as state: FullBackupState, from drive: DriveClient) async throws
        -> Int
    {
        let store = store(state, drive, isTurningOff: true, prefix: RecordingName.root)
        let stored = StoredRecordings(try await store.files(), owner: owner)
        clearCopies()
        guard let line = state.recordingsLine else { return stored.count(outside: nil) }
        let removal = await SideBySide.run(stored.names(of: line)) {
            try await store.delete($0.text)
        }
        try Task.checkCancellation()
        if let error = removal.error { throw error }
        return stored.count(outside: line)
    }

    public func player() throws -> MediaRestorer? {
        let restored =
            try database.restoredBackup() == nil ? nil : RestoredBackup.load(in: dataDirectory)
        let state = try FullBackupState.load(in: dataDirectory)
        guard let account = state?.account ?? restored?.account else { return nil }
        let current = try database.currentBackupLine()
        let owner = owner
        return MediaRestorer(
            connect: { [connect] in
                let drive = await connect()
                guard try await drive.account().id == account else {
                    throw FullBackupError.otherAccount
                }
                return drive
            },
            mediaFolder: MediaFolder(dataDirectory: dataDirectory),
            find: { drive, file in
                for line in [current?.id, current?.source].compactMap({ $0 }) {
                    let name = RecordingName(owner: owner, line: line, file: file).text
                    let copies = StoredRecordings(try await drive.list(named: name), owner: owner)
                    if let copy = copies.copy(of: file, in: line) {
                        return try DriveFile.onlyCopy(of: copy.name, in: [copy])
                    }
                }
                let stored = StoredRecordings(try await drive.list(), owner: owner)
                guard let copy = stored.copy(of: file, preferring: nil) else {
                    throw RestoreError.notOnDrive(file)
                }
                return try DriveFile.onlyCopy(of: copy.name, in: [copy])
            }
        )
    }

    var owner: String { keys.fingerprint.map { String(format: "%02x", $0) }.joined() }

    private var unsavedRecordings: Int {
        PendingMediaRows.count(in: MediaFolder(dataDirectory: dataDirectory))
    }

    func wholeSize(of recording: SavedRecording) -> Int64? {
        guard let url = try? MediaFolder(dataDirectory: dataDirectory).url(for: recording.file),
            let size = try? EncryptedFileStore.size(of: url), size >= recording.bytes
        else { return nil }
        return Int64(size)
    }

    func isOnThisMac(_ file: String) -> Bool {
        guard let url = try? MediaFolder(dataDirectory: dataDirectory).url(for: file) else {
            return false
        }
        return FileManager.default.fileExists(atPath: url.path)
    }
}
