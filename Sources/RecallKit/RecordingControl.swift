import Foundation
import RecallCore
import RecallStorage
import os

public struct RecordingControl: Sendable {
    public static let fileName = "control.json"
    static let lockWait: TimeInterval = 0.25
    static let saveAttempts = 50

    public let dataDirectory: URL

    public init(dataDirectory: URL) {
        self.dataDirectory = dataDirectory
    }

    public var fileURL: URL {
        dataDirectory.appendingPathComponent(Self.fileName)
    }

    public func read() throws -> RecordingState {
        guard let last = LastRecordingState.watched(fileURL) else { return try decode(contents()) }
        return try last.follow { try recalled(contents(), from: $0) }
    }

    private func recalled(_ data: Data?, from last: RecordingState?) throws -> RecordingState {
        guard data != nil else {
            return RecordChoiceFile.applied(to: last?.storable ?? .notSaved, in: dataDirectory)
        }
        return try decode(data).filled(from: last)
    }

    private func contents() throws -> Data? {
        var attempts = 3
        while true {
            attempts -= 1
            do {
                return try Data(contentsOf: fileURL)
            } catch CocoaError.fileReadNoSuchFile where controlIsMissing() {
                return nil
            } catch CocoaError.fileReadNoSuchFile where attempts > 0 {
                continue
            } catch {
                throw RecordingControlError(path: fileURL.path, reason: "\(error)")
            }
        }
    }

    private func decode(_ data: Data?) throws -> RecordingState {
        guard let data else { return .notSaved }
        do {
            return RecordChoiceFile.applied(
                to: try JSONDecoder().decode(RecordingState.self, from: data),
                in: dataDirectory
            )
        } catch {
            throw RecordingControlError(path: fileURL.path, reason: "\(error)")
        }
    }

    public func currentOrPaused() -> RecordingState {
        (try? read()) ?? .unreadable
    }

    @discardableResult
    public func update(_ change: (inout RecordingState) -> Void) throws -> RecordingState {
        try update(reaching: { _ in }, change)
    }

    @discardableResult
    package func update(
        waitingUpTo lockWait: TimeInterval,
        _ change: (inout RecordingState) -> Void
    ) throws -> RecordingState {
        try update(waitingUpTo: lockWait, reaching: { _ in }, change)
    }

    enum SaveStep {
        case waiting, changed, saved
    }

    @discardableResult
    func update(
        waitingUpTo lockWait: TimeInterval = Self.lockWait,
        reaching step: (SaveStep) -> Void,
        onlyToRepair: Bool = false,
        _ change: (inout RecordingState) -> Void
    ) throws -> RecordingState {
        do {
            return try saveChange(
                waitingUpTo: lockWait,
                reaching: step,
                onlyToRepair: onlyToRepair,
                change
            )
        } catch {
            if onlyToRepair { throw error }
            return try keepUnsaved(change, after: error)
        }
    }

    package var holdsUnsavedPause: Bool { LastRecordingState.watched(fileURL)?.hold != nil }

    private var holdChanges: Int { LastRecordingState.watched(fileURL)?.holdChanges ?? 0 }

    func stamp() -> SwitchStamp { SwitchStamp(file: fileStamp(), holdChanges: holdChanges) }

    private func keepUnsaved(
        _ change: (inout RecordingState) -> Void,
        after error: any Error
    ) throws -> RecordingState {
        guard let last = LastRecordingState.watched(fileURL) else { throw error }
        _ = try? read()
        let onFile = last.state ?? .notSaved
        var asked = onFile
        asked.paused = false
        change(&asked)
        if asked.paused {
            guard !onFile.keepsPause(until: asked.pausedUntil) else { throw error }
            var wanted = last.hold.map { onFile.held(until: $0.until) } ?? asked
            change(&wanted)
            last.keepPaused(until: wanted.pausedUntil)
            throw RecordingControlError(
                path: fileURL.path,
                reason: (error as? RecordingControlError)?.reason ?? error.localizedDescription,
                isUnsavedChange: true,
                isPausedAnyway: true
            )
        }
        if let hold = last.hold {
            var wanted = onFile.held(until: hold.until)
            change(&wanted)
            if !wanted.paused, wanted == onFile {
                last.release(hold)
                return onFile
            }
        }
        throw error
    }

    private func saveChange(
        waitingUpTo lockWait: TimeInterval,
        reaching step: (SaveStep) -> Void,
        onlyToRepair: Bool,
        _ change: (inout RecordingState) -> Void
    ) throws -> RecordingState {
        let asked = fileStamp()
        _ = try read()
        let last = LastRecordingState.watched(fileURL)
        let known = last?.state
        let hold = last?.hold
        step(.waiting)
        let saved: Result<RecordingState, any Error>
        do {
            saved = try ProcessLock.withControlLock(in: dataDirectory, timeout: lockWait) {
                Result {
                    try save(change, since: asked, reaching: step, onlyToRepair: onlyToRepair)
                }
            }
        } catch {
            if onlyToRepair { throw error }
            saved = Result { try save(change, since: asked, reaching: step, withoutLock: error) }
        }
        let state = try saved.get().withSavedPause
        _ = try? last?.follow(releasing: hold) {
            try recalled(contents(), from: $0 == known ? state : $0)
        }
        return state
    }

    @discardableResult
    func repair(reaching step: (SaveStep) -> Void = { _ in }) throws -> RecordingState {
        try update(reaching: step, onlyToRepair: true) { _ in }
    }

    private func needsRepair() -> Bool {
        guard let last = LastRecordingState.watched(fileURL),
            FileManager.default.fileExists(atPath: dataDirectory.path)
        else { return false }
        if last.hold != nil { return true }
        do {
            let data = try contents()
            return try recalled(data, from: last.state).knowsMore(than: decode(data))
        } catch {
            return false
        }
    }

    private func save(
        _ change: (inout RecordingState) -> Void,
        since asked: FileStamp?,
        reaching step: (SaveStep) -> Void,
        onlyToRepair: Bool = false,
        withoutLock lockError: (any Error)? = nil
    ) throws -> RecordingState {
        for _ in 0..<Self.saveAttempts {
            let stamp = fileStamp()
            let before = try contents()
            let last = LastRecordingState.watched(fileURL)
            let hold = last?.hold
            let onFile = try recalled(before, from: last?.state)
            let old = hold.map { onFile.held(until: $0.until) } ?? onFile
            if onlyToRepair, hold == nil, try !old.knowsMore(than: decode(before)) { return old }
            var state = old
            change(&state)
            if state.recordsMore(than: old) {
                if let lockError { throw notSaved(Self.reason(lockError)) }
                guard stamp == asked else { throw notSaved(Self.overtaken) }
            }
            let data = try encode(state)
            let staged = try stage(data)
            defer { unlink(staged.path) }
            step(.changed)
            guard try contents() == before, fileStamp() == stamp, last?.hold == hold else {
                continue
            }
            try replaceFile(with: staged)
            step(.saved)
            if try contents() == data { return state }
        }
        throw notSaved(Self.busy)
    }

    private func notSaved(_ reason: String) -> RecordingControlError {
        RecordingControlError(path: fileURL.path, reason: reason, isUnsavedChange: true)
    }

    private static let overtaken = "It was changed again at the same moment. Try again."
    private static let busy = "Another Recall process is changing it. Try again."

    private static func reason(_ lockError: any Error) -> String {
        switch lockError {
        case StorageError.keyLockFailed(_, EWOULDBLOCK), StorageError.lockWaitTimedOut: busy
        default: "\(lockError)"
        }
    }

    public func write(_ state: RecordingState) throws {
        let staged = try stage(encode(state))
        defer { unlink(staged.path) }
        try replaceFile(with: staged)
    }

    private func encode(_ state: RecordingState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(state)
    }

    private func stage(_ data: Data) throws -> URL {
        try FileManager.default.createDirectory(
            at: dataDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let staged = dataDirectory.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString)")
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.fileError() }
        defer { close(descriptor) }
        do {
            try FileHandle(fileDescriptor: descriptor).write(contentsOf: data)
            guard fsync(descriptor) == 0 else { throw Self.fileError() }
        } catch {
            unlink(staged.path)
            throw error
        }
        return staged
    }

    private func replaceFile(with staged: URL) throws {
        guard rename(staged.path, fileURL.path) == 0 else { throw Self.fileError() }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    public func observe(
        every interval: TimeInterval = 0.5,
        onChange: @escaping @Sendable (RecordingState) -> Void
    ) -> RecordingObservation {
        observeReads(every: interval) { onChange($0 ?? .unreadable) }
    }

    func observeReads(
        every interval: TimeInterval = 0.5,
        afterRead: @escaping @Sendable () -> Void = {},
        onRead: @escaping @Sendable (RecordingState?) -> Void
    ) -> RecordingObservation {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "io.github.harsha0912.recall.control")
        )
        let last = LastRecordingState.watch(fileURL)
        var lastStamp = fileStamp()
        var lastHoldChanges = holdChanges
        var lastChoice = RecordChoiceFile.seen(in: dataDirectory)
        var unrepaired = needsRepair()
        let observation = RecordingObservation(timer: timer, last: last, initial: try? read())
        let latest = observation.latest
        let leeway = DispatchTimeInterval.milliseconds(Int(interval * 500))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        last.whenHeld(observation.id) {
            timer.schedule(deadline: .now(), repeating: interval, leeway: leeway)
        }
        timer.setEventHandler {
            let stamp = fileStamp()
            let holds = holdChanges
            let choice = RecordChoiceFile.seen(in: dataDirectory)
            let previous = latest.withLock { value in
                defer { value.retry = false }
                return value
            }
            guard
                stamp == nil || stamp != lastStamp || previous.state == nil || previous.retry
                    || unrepaired || holdsUnsavedPause || holds != lastHoldChanges
                    || choice != lastChoice
            else { return }
            lastStamp = stamp
            lastHoldChanges = holds
            lastChoice = choice
            let now = try? read()
            afterRead()
            unrepaired = needsRepair()
            if unrepaired { _ = try? repair() }
            latest.withLock { $0.state = now }
            if now != previous.state || previous.retry {
                onRead(now)
            }
        }
        timer.resume()
        return observation
    }

    private func controlIsMissing() -> Bool {
        var info = stat()
        guard lstat(fileURL.path, &info) != 0, errno == ENOENT else { return false }
        var directory = dataDirectory
        while stat(directory.path, &info) != 0 {
            guard errno == ENOENT, lstat(directory.path, &info) != 0, errno == ENOENT else {
                return false
            }
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { return false }
            directory = parent
        }
        return true
    }

    func fileStamp() -> FileStamp? {
        var info = stat()
        guard stat(fileURL.path, &info) == 0 else {
            return errno == ENOENT && controlIsMissing() ? .missing : nil
        }
        return .of(info)
    }
}

enum FileStamp: Equatable {
    case missing
    case present(
        modified: Int,
        modifiedNanos: Int,
        changed: Int,
        changedNanos: Int,
        inode: UInt64,
        size: Int64
    )

    static func of(_ info: stat) -> FileStamp {
        .present(
            modified: info.st_mtimespec.tv_sec,
            modifiedNanos: info.st_mtimespec.tv_nsec,
            changed: info.st_ctimespec.tv_sec,
            changedNanos: info.st_ctimespec.tv_nsec,
            inode: info.st_ino,
            size: info.st_size
        )
    }
}

public final class RecordingObservation: Sendable {
    private let timer: any DispatchSourceTimer
    private let last: LastRecordingState
    let id = UUID()

    package let initial: RecordingState
    fileprivate let latest: OSAllocatedUnfairLock<(state: RecordingState?, retry: Bool)>

    init(timer: any DispatchSourceTimer, last: LastRecordingState, initial: RecordingState?) {
        self.timer = timer
        self.last = last
        self.initial = initial ?? .unreadable
        latest = OSAllocatedUnfairLock(initialState: (state: initial, retry: false))
    }

    package func recheckIfDifferent(from state: RecordingState) {
        latest.withLock { value in
            if state != (value.state ?? .unreadable) {
                value.retry = true
            }
        }
    }

    public func cancel() {
        last.whenHeld(id, nil)
        timer.cancel()
    }

    deinit {
        last.whenHeld(id, nil)
        timer.cancel()
    }
}

public struct RecordingControlError: Error, Equatable, CustomStringConvertible {
    public var path: String
    public var reason: String
    public var isUnsavedChange = false
    public var isPausedAnyway = false

    public var description: String {
        guard !isPausedAnyway else {
            return "Recall is paused, but could not save that in \(path): \(reason) "
                + "It keeps trying. Until then, a restart may not keep the pause."
        }
        guard !isUnsavedChange else { return "Could not change \(path): \(reason)" }
        return "Cannot read \(path): \(reason) The Recall app stays paused until this is fixed. "
            + "Quit Recall from its menu. Make sure the file is an ordinary file you can open, "
            + "holding only {\"paused\": true}. Then open Recall "
            + "again and choose your switches before you resume. "
            + "Do not delete it, because it holds your recording switches."
    }
}
