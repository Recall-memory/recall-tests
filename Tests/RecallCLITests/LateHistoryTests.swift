import Foundation
import RecallCore
import Security
import Testing

@testable import RecallCLI
@testable import RecallKit
@testable import RecallServer
@testable import RecallStorage

private final class CountingKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    private var added = 0
    private var read = 0
    private var refused = false

    init(key: Data? = DatabaseKey.random()) { self.key = key }

    var adds: Int { lock.withLock { added } }
    var reads: Int { lock.withLock { read } }

    func refuse(_ refuses: Bool) { lock.withLock { refused = refuses } }

    func readKey(named name: KeyName) throws -> Data? {
        try lock.withLock {
            read += 1
            guard !refused else { throw StorageError.keychain(status: errSecInteractionNotAllowed) }
            return key
        }
    }

    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        lock.withLock {
            added += 1
            guard self.key == nil else { return false }
            self.key = key
            return true
        }
    }
}

private struct NewMac {
    let folder: URL
    let keyStore: CountingKeyStore

    init(keyStore: CountingKeyStore = CountingKeyStore()) throws {
        self.keyStore = keyStore
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-late-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    var file: URL { folder.appendingPathComponent(RecallDatabase.fileName) }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    func hide(_ apps: [String]) throws {
        let list = apps.map { "\"\($0)\"" }.joined(separator: ",")
        try write("{\"claudeHiddenBundleIDs\":[\(list)]}", to: UserSettings.fileName)
    }

    func record() throws {
        let database = try RecallDatabase.open(in: folder, keyStore: keyStore)
        let apps = [
            ("Notes", "com.apple.Notes", "Garden"), ("Vault", "com.example.Vault", "Cellar"),
        ]
        for (app, bundleID, title) in apps {
            try database.moments.insert(
                Moment(
                    timestamp: Date().addingTimeInterval(-300),
                    appName: app,
                    bundleID: bundleID,
                    windowTitle: title,
                    text: "ledger \(title)",
                    source: .accessibility,
                    updatedAt: Date()
                )
            )
        }
    }

    func session(finish: @escaping @Sendable () -> Void = {}) -> MCPSession {
        MCPSession(dataDirectory: folder, finish: finish)
    }

    func queries() -> RecallQueries? { session().lateQueries(keyStore: keyStore) }
}

private let ask = """
    {"jsonrpc":"2.0","id":1,"method":"tools/call",\
    "params":{"name":"get_current_context","arguments":{}}}
    """

@Test func aChatOpenedBeforeRecallRecordsReadsTheHistoryOnceItIsThere() async throws {
    let mac = try NewMac()
    defer { mac.remove() }
    let apps = "com.example.Vault"
    let steps: [() throws -> Void] = [
        {},
        {
            try mac.hide([apps])
            try mac.record()
        },
        { try mac.hide([apps, "com.apple.Notes"]) },
        {
            try FileManager.default.moveItem(
                at: mac.folder,
                to: mac.folder.appendingPathExtension("aside")
            )
        },
    ]
    defer { try? FileManager.default.removeItem(at: mac.folder.appendingPathExtension("aside")) }
    var waiting = steps
    var failure: (any Error)?
    var replies: [String] = []
    var opened = 0
    let session = mac.session()

    await MCPStdio.run(
        MCPServer(nothingRecordedIn: mac.folder),
        reopen: {
            session.lateQueries(keyStore: mac.keyStore).map {
                opened += 1
                return MCPServer(queries: $0)
            }
        },
        readLine: {
            guard !waiting.isEmpty else { return nil }
            do { try waiting.removeFirst()() } catch { failure = error }
            return ask
        },
        write: { replies.append(String(decoding: $0, as: UTF8.self)) }
    )

    #expect(failure == nil)
    try #require(replies.count == steps.count)
    #expect(replies[0].contains("no history is there yet"))
    #expect(replies[1].contains("Garden"))
    #expect(!replies[2].contains("Garden"))
    #expect(replies[3].contains("moved, replaced or deleted"))
    #expect(replies.allSatisfy { !$0.contains("Cellar") && !$0.contains("Vault") })
    #expect(opened == 1)
}

@Test func onlyAQuestionLooksForTheHistoryAgain() async throws {
    let mac = try NewMac()
    defer { mac.remove() }
    var looks = 0
    var input = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#,
        "not json",
        ask,
        #"{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"now"}}"#,
        #"{"jsonrpc":"2.0","id":5,"method":"resources/read","params":{}}"#,
    ]
    await MCPStdio.run(
        MCPServer(nothingRecordedIn: mac.folder),
        reopen: {
            looks += 1
            return nil
        },
        readLine: { input.isEmpty ? nil : input.removeFirst() },
        write: { _ in }
    )
    #expect(looks == 3)
}

enum Doubt: CaseIterable, Sendable {
    case nothingInside, copyBeside, unfinishedRestore, restoredBefore, closing, lostSettings
}

@Test(arguments: Doubt.allCases)
func aHistoryInDoubtIsNotRead(_ doubt: Doubt) throws {
    let mac = try NewMac()
    defer { mac.remove() }
    if doubt == .nothingInside {
        _ = try RecallDatabase.open(in: mac.folder, keyStore: mac.keyStore)
        #expect(mac.queries() == nil)
        try mac.record()
        #expect(mac.queries() != nil)
        return
    }
    try mac.record()
    try #require(mac.queries() != nil)
    switch doubt {
    case .nothingInside: break
    case .copyBeside: try mac.write("copy", to: "recall.db-backup-20261201-120000")
    case .unfinishedRestore: try mac.write("{}", to: UnfinishedRestore.fileName)
    case .restoredBefore: try mac.write("{}", to: RestoredBackup.fileName)
    case .closing: try RecallSessions.requestStop(.update, hold: 600, in: mac.folder)
    case .lostSettings: try mac.write("{", to: UserSettings.fileName)
    }
    #expect(mac.queries() == nil)
}

@Test func aHistoryFileWithoutContentGetsNoKey() throws {
    let mac = try NewMac(keyStore: CountingKeyStore(key: nil))
    defer { mac.remove() }
    try mac.write("", to: RecallDatabase.fileName)

    #expect(mac.queries() == nil)
    #expect(mac.keyStore.adds == 0)
    #expect(try Data(contentsOf: mac.file).isEmpty)
}

@Test func aHistoryFromAnOlderRecallIsLeftAsItIs() throws {
    let key = DatabaseKey.random()
    let mac = try NewMac(keyStore: CountingKeyStore(key: key))
    defer { mac.remove() }
    try Schema.migrate(
        try Database(url: mac.file, key: key),
        steps: Array(Schema.migrations.prefix(4))
    )
    func version() throws -> Int { try Schema.version(of: try Database(url: mac.file, key: key)) }
    let before = try version()
    try #require(before > 0 && before < Schema.latestVersion)

    #expect(mac.queries() == nil)

    #expect(DatabaseUpgrade.backups(in: mac.folder).isEmpty)
    #expect(try version() == before)
}

@Test(.timeLimit(.minutes(5)))
func aChatOpenedBeforeTheFolderExistsIsListedAndCloses() async throws {
    let mac = try NewMac()
    defer { mac.remove() }
    mac.remove()
    let (finished, signal) = AsyncStream.makeStream(of: Void.self)
    let session = mac.session { signal.yield() }
    #expect(throws: SessionFailure.self) { try session.register() }
    var failure: (any Error)?
    var questions = 0
    var replies: [String] = []

    await MCPStdio.run(
        MCPServer(nothingRecordedIn: mac.folder),
        drain: session.drain,
        reopen: {
            session.lateQueries(keyStore: mac.keyStore).map { MCPServer(queries: $0) }
        },
        readLine: {
            questions += 1
            guard questions < 3 else { return nil }
            if questions == 2 { do { try mac.record() } catch { failure = error } }
            return ask
        },
        write: { replies.append(String(decoding: $0, as: UTF8.self)) }
    )

    #expect(failure == nil)
    try #require(replies.count == 2)
    #expect(!replies[0].contains("Garden") && replies[1].contains("Garden"))
    try #require(RecallSessions.live(in: mac.folder).count == 1)
    try RecallSessions.requestStop(.quit, hold: 600, in: mac.folder)
    var waiting = finished.makeAsyncIterator()
    #expect(await waiting.next() != nil)
    #expect(RecallSessions.live(in: mac.folder).isEmpty)
    #expect(session.lateQueries(keyStore: mac.keyStore) == nil)
}

@Test func aChatThatCannotBeListedReadsNothing() throws {
    let mac = try NewMac()
    defer { mac.remove() }
    try mac.write("", to: RecallSessions.folderName)
    try mac.record()
    let session = mac.session()

    #expect(session.lateQueries(keyStore: mac.keyStore) == nil)
    #expect(mac.keyStore.reads == 1)

    try FileManager.default.removeItem(at: RecallSessions.folder(in: mac.folder))
    #expect(session.lateQueries(keyStore: mac.keyStore) != nil)
    #expect(RecallSessions.live(in: mac.folder).count == 1)
}

@Test func aChatIsListedAgainInAFolderMadeAnew() throws {
    let mac = try NewMac()
    defer { mac.remove() }
    let session = mac.session()
    try session.register()
    mac.remove()
    try mac.record()
    #expect(RecallSessions.live(in: mac.folder).isEmpty)

    #expect(session.lateQueries(keyStore: mac.keyStore) != nil)

    #expect(RecallSessions.live(in: mac.folder).count == 1)
}

@Test func aRefusedKeyIsAskedForOnlyOnce() throws {
    let mac = try NewMac()
    defer { mac.remove() }
    try mac.record()
    let session = mac.session()
    mac.keyStore.refuse(true)
    let before = mac.keyStore.reads

    #expect(session.lateQueries(keyStore: mac.keyStore) == nil)
    #expect(mac.keyStore.reads == before + 1)
    mac.keyStore.refuse(false)
    #expect(session.lateQueries(keyStore: mac.keyStore) == nil)

    #expect(mac.keyStore.reads == before + 1)
    #expect(mac.queries() != nil)
}
