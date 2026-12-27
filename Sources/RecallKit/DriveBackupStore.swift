import Foundation
import RecallDrive
import RecallStorage
import os

actor DriveBackupStore: BackupStore {
    static let prefix = "backup/"
    static let checksEvery: Duration = .seconds(1)
    static let waits: [Duration] = [.seconds(2), .seconds(10), .seconds(30), .seconds(60)]

    private let drive: DriveClient
    private let account: String
    private let prefix: String
    private let mayContinue: @Sendable () throws -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private var known: [String: [DriveFile]] = [:]
    private var isDown = false
    private let foundOldArchive = OSAllocatedUnfairLock(initialState: false)

    nonisolated var hasOldArchive: Bool { foundOldArchive.withLock { $0 } }

    init(
        drive: DriveClient,
        account: String,
        prefix: String = DriveBackupStore.prefix,
        mayContinue: @escaping @Sendable () throws -> Void = {},
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.drive = drive
        self.account = account
        self.prefix = prefix
        self.mayContinue = mayContinue
        self.sleep = sleep
    }

    func list() async throws -> [BackupFile] {
        try await refresh()
        return lastListed()
    }

    func lastListed() -> [BackupFile] {
        known.compactMap { name, copies in
            copies.first.map { BackupFile(name: name, bytes: $0.size ?? 0) }
        }
    }

    func files() async throws -> [DriveFile] {
        try await refresh()
        return known.values.compactMap(\.first)
    }

    func put(_ file: URL, as name: String) async throws { _ = try await save(file, as: name) }

    func save(_ file: URL, as name: String, holding bytes: Int64 = 0) async throws -> DriveFile {
        try await save(as: name) { [drive] in
            try await drive.upload(file, name: name, holding: bytes)
        }
    }

    func save(copyOf file: DriveFile, as name: String) async throws -> DriveFile {
        try await save(as: name) { [drive] in try await drive.copy(file, name: name) }
    }

    private func save(
        as name: String,
        _ work: @escaping @Sendable () async throws -> DriveFile
    ) async throws -> DriveFile {
        try mayContinue()
        let hadCopies = known[name]?.isEmpty == false
        let (saved, tries) = try await counted(work)
        guard hadCopies || tries > 1 else {
            known[name] = [saved]
            return saved
        }
        try await look(for: name)
        for copy in known[name] ?? [] where copy.id != saved.id {
            try await retrying { [drive] in try await drive.delete(id: copy.id) }
        }
        known[name] = [saved]
        return saved
    }

    func hasSeveral(_ name: String) -> Bool { (known[name]?.count ?? 0) > 1 }

    func keepNewest(_ name: String) async throws {
        try mayContinue()
        guard let copies = known[name], let kept = copies.first else { return }
        for copy in copies where copy.id != kept.id {
            try await retrying { [drive] in try await drive.delete(id: copy.id) }
        }
        known[name] = [kept]
    }

    func download(_ file: DriveFile, to destination: URL) async throws {
        try mayContinue()
        try await retrying { [drive] in try await drive.download(file, to: destination) }
    }

    func get(_ name: String, to destination: URL) async throws {
        try mayContinue()
        if known[name] == nil { try await look(for: name) }
        guard let copy = known[name]?.first else { throw CocoaError(.fileReadNoSuchFile) }
        try await retrying { [drive] in try await drive.download(copy, to: destination) }
    }

    func delete(_ name: String) async throws {
        try mayContinue()
        if known[name] == nil { try await look(for: name) }
        for copy in known[name] ?? [] {
            try await retrying { [drive] in try await drive.delete(id: copy.id) }
        }
        known[name] = nil
    }

    func requireRoom(for bytes: Int64) async throws {
        if let free = try await freeBytes(), free < bytes {
            throw FullBackupError.driveNearlyFull(needed: bytes, free: free)
        }
    }

    func freeBytes() async throws -> Int64? { try await ownAccount().free }

    private func ownAccount() async throws -> DriveAccount {
        try mayContinue()
        let found = try await retrying { [drive] in try await drive.account() }
        guard found.id == account else { throw DriveError.accountChanged }
        return found
    }

    private func refresh() async throws {
        _ = try await ownAccount()
        let files = try await retrying { [drive] in try await drive.list() }
        if files.contains(where: { MediaArchiver.isArchived($0.name) }) {
            foundOldArchive.withLock { $0 = true }
        }
        known = Dictionary(
            grouping: files.filter { $0.name.hasPrefix(prefix) },
            by: \.name
        ).mapValues { $0.sorted { $1.isOlder(than: $0) } }
    }

    private func look(for name: String) async throws {
        _ = try await ownAccount()
        let copies = try await retrying { [drive] in try await drive.list(named: name) }
        known[name] = copies.sorted { $1.isOlder(than: $0) }
    }

    private func retrying<Value: Sendable>(
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await counted(work).value
    }

    private func counted<Value: Sendable>(
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, tries: Int) {
        let waits = isDown ? [] : Self.waits
        do {
            let done = try await whileAllowed { [sleep, mayContinue] in
                for (index, wait) in waits.enumerated() {
                    do {
                        return (value: try await work(), tries: index + 1)
                    } catch  where Self.isPassing(error) {
                        try Task.checkCancellation()
                        try await sleep(wait)
                        try mayContinue()
                    }
                }
                return (value: try await work(), tries: waits.count + 1)
            }
            isDown = false
            return done
        } catch {
            isDown = Self.isPassing(error)
            throw error
        }
    }

    private func whileAllowed<Value: Sendable>(
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { [mayContinue] group in
            group.addTask { try await work() }
            group.addTask {
                while true {
                    try await Task.sleep(for: Self.checksEvery)
                    try mayContinue()
                }
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    static func isPassing(_ error: any Error) -> Bool {
        switch error {
        case DriveError.http(let status): [403, 408, 429].contains(status) || status >= 500
        case DriveError.incompleteListing, DriveError.uploadMismatch,
            DriveError.downloadMismatch:
            true
        case let error as URLError: error.code != .cancelled
        default: false
        }
    }
}
