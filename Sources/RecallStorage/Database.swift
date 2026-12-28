import Foundation
import SQLCipher

final class Database {
    static let busyTimeoutMilliseconds: Int32 = 5_000

    static let sqlCipherStartStatus: Int32 = sqlite3_initialize()

    private let url: URL
    private let key: MaskedKey
    private let handle: OpaquePointer

    private let lock = NSRecursiveLock()

    private var afterCommit: [() -> Void] = []

    let failedSaves = FailedSaves()
    let savedPages = SavedPages()
    var hasDamagedBackupTables = false
    var momentSpan = MomentSpan()
    var knownApps: [Bool: KnownApps] = [:]

    init(
        url: URL,
        key: Data,
        exclusive: Bool = false,
        creates: Bool = true,
        busyMilliseconds: Int32 = busyTimeoutMilliseconds
    ) throws {
        self.url = url
        self.key = MaskedKey(key)
        guard key.count == DatabaseKey.byteCount else {
            throw StorageError.badKeyLength(key.count)
        }
        let started = Self.sqlCipherStartStatus
        guard started == SQLITE_OK else {
            throw StorageError.sqlite(code: started, message: "SQLCipher did not start")
        }
        var connection: OpaquePointer?
        let create = creates ? SQLITE_OPEN_CREATE : 0
        let flags = SQLITE_OPEN_READWRITE | create | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard status == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(connection)
            throw StorageError.sqlite(code: status, message: message)
        }
        handle = connection
        sqlite3_busy_timeout(handle, busyMilliseconds)

        try requireSQLCipher()
        try unlock(with: key, exclusive: exclusive)
        for register in [HiddenFunction.register, ExcludedFunction.register] {
            let registered = register(handle)
            guard registered == SQLITE_OK else {
                throw StorageError.sqlite(code: registered, message: lastErrorMessage)
            }
        }
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA secure_delete = ON")
        try execute("PRAGMA checkpoint_fullfsync = ON")
    }

    deinit {
        sqlite3_close(handle)
    }

    func connectAgain() throws -> Database {
        try Database(url: url, key: key.plain, creates: false)
    }

    func setBusyTimeout(milliseconds: Int32) {
        sqlite3_busy_timeout(handle, milliseconds)
    }

    func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        if status != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errorMessage)
            throw StorageError.sqlite(code: status, message: message)
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else {
            throw StorageError.sqlite(code: status, message: lastErrorMessage)
        }
        return Statement(handle: statement, database: self)
    }

    var changes: Int {
        Int(sqlite3_changes(handle))
    }

    var totalChanges: Int64 {
        sqlite3_total_changes64(handle)
    }

    var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    var lastErrorMessage: String {
        String(cString: sqlite3_errmsg(handle))
    }

    func locked<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func whileWanted<Result>(_ body: () throws -> Result) throws -> Result {
        try whileWanted({ try Task.checkCancellation() }, body)
    }

    func whileWanted<Result>(
        _ check: @escaping () throws -> Void,
        _ body: () throws -> Result
    ) throws -> Result {
        try locked {
            try check()
            let watch = StopWatch(check)
            sqlite3_progress_handler(
                handle,
                1_000,
                { context in
                    guard let context else { return 0 }
                    let watch = Unmanaged<StopWatch>.fromOpaque(context).takeUnretainedValue()
                    return watch.stops() ? 1 : 0
                },
                Unmanaged.passUnretained(watch).toOpaque()
            )
            defer { sqlite3_progress_handler(handle, 0, nil, nil) }
            return try withExtendedLifetime(watch) {
                do {
                    return try body()
                } catch StorageError.sqlite(let code, let message)
                    where code & 0xff == SQLITE_INTERRUPT
                {
                    throw watch.reason ?? StorageError.sqlite(code: code, message: message)
                }
            }
        }
    }

    func inTransaction<Result>(_ body: () throws -> Result) throws -> Result {
        try locked {
            try execute("BEGIN IMMEDIATE")
            afterCommit = []
            do {
                let result = try body()
                try execute("COMMIT")
                let committed = afterCommit
                afterCommit = []
                for action in committed { action() }
                return result
            } catch {
                afterCommit = []
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    func inWriteScope<Result>(_ body: () throws -> Result) throws -> Result {
        try locked {
            guard sqlite3_get_autocommit(handle) == 0 else {
                return try inTransaction(body)
            }
            try execute("SAVEPOINT recall_write")
            let queued = afterCommit.count
            do {
                let result = try body()
                try execute("RELEASE recall_write")
                return result
            } catch {
                afterCommit.removeSubrange(min(queued, afterCommit.count)...)
                try? execute("ROLLBACK TO recall_write")
                try? execute("RELEASE recall_write")
                throw error
            }
        }
    }

    func whenCommitted(_ action: @escaping () -> Void) {
        locked {
            guard sqlite3_get_autocommit(handle) == 0 else { return action() }
            afterCommit.append(action)
        }
    }

    private func requireSQLCipher() throws {
        let statement = try prepare("PRAGMA cipher_version")
        guard try statement.step(), statement.string(at: 0) != nil else {
            throw StorageError.notSQLCipher
        }
    }

    private func unlock(with key: Data, exclusive: Bool) throws {
        let hex = key.map { String(format: "%02x", $0) }.joined()
        do {
            try execute("PRAGMA key = \"x'\(hex)'\"")
        } catch StorageError.sqlite(let code, let message) {
            throw StorageError.keyNotAccepted(code: code, message: message)
        }
        if exclusive {
            try execute("PRAGMA locking_mode = EXCLUSIVE")
        }

        do {
            try execute("SELECT count(*) FROM sqlite_master")
        } catch StorageError.sqlite(let code, _) where code == SQLITE_NOTADB {
            throw StorageError.wrongKey
        }
    }
}

private final class StopWatch {
    private let check: () throws -> Void
    private(set) var reason: (any Error)?

    init(_ check: @escaping () throws -> Void) { self.check = check }

    func stops() -> Bool {
        do {
            try check()
            return false
        } catch {
            reason = error
            return true
        }
    }
}
