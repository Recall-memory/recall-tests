import Foundation
import os

public final class RecallDatabase: @unchecked Sendable {
    public let moments: MomentStore
    public let audioSegments: AudioSegmentStore
    public let transcripts: TranscriptStore
    public let video: VideoStore
    public let embeddings: EmbeddingStore
    public let pins: PinStore

    let database: Database
    let fileURL: URL
    private let identity: HistoryFileID?
    let purgeMarker: URL
    let purgeRunning = NSLock()
    var rewrittenMark: Data?
    var unnamedNoteRetry = UnnamedNoteRetry()
    let isDeletingInBatches = OSAllocatedUnfairLock(initialState: false)
    var noteFlushes = 0

    static let openAttempts = 3
    static let automaticWait: TimeInterval = 10
    static let walCheckpointPages = 256
    static let walSizeLimitBytes = 1_048_576

    public init(
        databaseURL: URL,
        keyStore: KeyStore,
        creates: Bool = true,
        needsHistory: Bool = false,
        isAutomatic: Bool = false,
        upgrade: DatabaseUpgrade = DatabaseUpgrade()
    ) throws {
        (database, identity) = try Self.connect(
            databaseURL: databaseURL,
            keyStore: keyStore,
            creates: creates,
            needsHistory: needsHistory,
            isAutomatic: isAutomatic,
            upgrade: upgrade
        )
        fileURL = databaseURL
        purgeMarker = URL(fileURLWithPath: databaseURL.path + "-purge-pending")
        moments = MomentStore(database: database)
        audioSegments = AudioSegmentStore(database: database)
        transcripts = TranscriptStore(database: database)
        video = VideoStore(
            database: database,
            coverage: CoverageFiles(dataDirectory: databaseURL.deletingLastPathComponent())
        )
        embeddings = EmbeddingStore(database: database)
        pins = PinStore(database: database)
    }

    init(again other: RecallDatabase) throws {
        guard other.isInPlace else { throw POSIXError(.ESTALE) }
        database = try other.database.connectAgain()
        identity = other.identity
        fileURL = other.fileURL
        purgeMarker = other.purgeMarker
        moments = MomentStore(database: database)
        audioSegments = AudioSegmentStore(database: database)
        transcripts = TranscriptStore(database: database)
        video = VideoStore(database: database, coverage: other.video.coverage)
        embeddings = EmbeddingStore(database: database)
        pins = PinStore(database: database)
    }

    init(
        sharing other: RecallDatabase,
        moments: MomentStore,
        pins: PinStore,
        video: VideoStore
    ) {
        database = other.database
        fileURL = other.fileURL
        identity = other.identity
        purgeMarker = other.purgeMarker
        self.moments = moments
        audioSegments = other.audioSegments
        transcripts = other.transcripts
        self.video = video
        embeddings = EmbeddingStore(database: other.database, hidden: moments.hidden)
        self.pins = pins
    }

    public func inTransaction<Result>(_ body: () throws -> Result) throws -> Result {
        try database.inTransaction(body)
    }

    package var isInPlace: Bool {
        identity != nil && HistoryFileID(path: fileURL.path) == identity
    }

    package func isStored(in folder: Int32) -> Bool {
        identity != nil && HistoryFileID(fileURL.lastPathComponent, in: folder) == identity
    }

    public func schemaVersion() throws -> Int {
        try database.locked { try Schema.version(of: database) }
    }

    enum OpenStep { case measured, opened }

    static func connect(
        databaseURL: URL,
        keyStore: KeyStore,
        creates: Bool = true,
        needsHistory: Bool = false,
        isAutomatic: Bool = false,
        upgrade: DatabaseUpgrade = DatabaseUpgrade(),
        during: (OpenStep) throws -> Void = { _ in }
    ) throws -> (Database, HistoryFileID?) {
        let key = try key(for: databaseURL, from: keyStore)
        let directory = databaseURL.deletingLastPathComponent()
        var needsHistory = needsHistory
        var attempt = 1
        while true {
            let isLast = attempt == openAttempts
            let connected = try ProcessLock.schema.held(
                in: directory,
                timeout: isAutomatic ? automaticWait : .infinity,
                whileWaiting: { DatabaseUpgrade.reportWaiting(in: directory) }
            ) {
                try connectOnce(
                    databaseURL,
                    key: key,
                    creates: creates,
                    needsHistory: &needsHistory,
                    upgrade: upgrade,
                    mustStay: !isLast,
                    during: during
                )
            }
            if let connected, isLast || connected.1 != nil { return connected }
            guard !isAutomatic else {
                throw StorageError.historyMissing(path: databaseURL.path)
            }
            guard HistoryFileID(path: databaseURL.path) != nil else { throw POSIXError(.ESTALE) }
            attempt += 1
        }
    }

    private static func connectOnce(
        _ databaseURL: URL,
        key: Data,
        creates: Bool,
        needsHistory: inout Bool,
        upgrade: DatabaseUpgrade,
        mustStay: Bool,
        during: (OpenStep) throws -> Void
    ) throws -> (Database, HistoryFileID?)? {
        let found = try storedVersion(
            databaseURL: databaseURL,
            key: key,
            creates: creates && !needsHistory
        )
        guard found > 0 || !needsHistory else {
            throw StorageError.historyMissing(path: databaseURL.path)
        }
        needsHistory = found > 0
        let needsUpgrade = found > 0 && found < Schema.latestVersion
        if needsUpgrade {
            try upgrade.run(databaseURL: databaseURL, key: key)
        }
        try during(.measured)
        guard let before = HistoryFileID(path: databaseURL.path) else {
            throw POSIXError(.ESTALE)
        }
        let database = try Database(url: databaseURL, key: key, creates: creates && found == 0)
        try during(.opened)
        if mustStay, HistoryFileID(path: databaseURL.path) != before { return nil }
        if found > 0 { try requireHistory(in: database, at: databaseURL) }
        guard try Schema.version(of: database) == (needsUpgrade ? Schema.latestVersion : found)
        else {
            if mustStay { return nil }
            throw POSIXError(.ESTALE)
        }
        if found == 0 {
            try HistoryStart.begin(
                databaseURL,
                in: databaseURL.deletingLastPathComponent()
            )
        }
        try database.execute("PRAGMA journal_mode = WAL")
        try database.execute("PRAGMA wal_autocheckpoint = \(walCheckpointPages)")
        try database.execute("PRAGMA journal_size_limit = \(walSizeLimitBytes)")
        try Schema.migrate(database)
        _ = try? BackupRetirement.finish(
            in: database,
            directory: databaseURL.deletingLastPathComponent()
        )
        if found == 0 {
            try Schema.markFreePagesScrubbed(database)
        }
        if try Schema.hasTable("backup_line", in: database) {
            database.hasDamagedBackupTables = BackupLine.isDamaged(at: databaseURL, key: key)
        }
        let after = HistoryFileID(path: databaseURL.path)
        return (database, before == after ? after : nil)
    }

    static func requireHistory(in database: Database, at url: URL) throws {
        guard try Schema.version(of: database) > 0 else {
            throw StorageError.historyMissing(path: url.path)
        }
    }

    private static func storedVersion(databaseURL: URL, key: Data, creates: Bool) throws -> Int {
        try Schema.version(of: try Database(url: databaseURL, key: key, creates: creates))
    }

    private static func key(for databaseURL: URL, from keyStore: KeyStore) throws -> Data {
        if let key = try keyStore.readKey(named: .database) {
            return key
        }
        return try ProcessLock.keyCreation.held(in: databaseURL.deletingLastPathComponent()) {
            if let key = try keyStore.readKey(named: .database) {
                return key
            }
            if fileHasData(at: databaseURL) {
                throw StorageError.keyMissingForExistingDatabase(path: databaseURL.path)
            }
            return try keyStore.loadOrCreateKey(named: .database)
        }
    }

    private static func fileHasData(at url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        return size > 0
    }
}
