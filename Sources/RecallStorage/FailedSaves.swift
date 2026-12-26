import Foundation
import SQLCipher
import os

final class FailedSaves: Sendable {
    private struct State {
        var total = 0
        var last = ""
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var total: Int { state.withLock { $0.total } }

    var last: String { state.withLock { $0.last } }

    func note(_ error: any Error) {
        guard Self.meansDamage(error) else { return }
        state.withLock {
            $0.total += 1
            $0.last = "\(error)"
        }
    }

    static func isCorrupt(_ error: any Error) -> Bool {
        (error as? StorageError)?.hasCode(in: [SQLITE_CORRUPT, SQLITE_NOTADB]) == true
    }

    static func meansDamage(_ error: any Error) -> Bool {
        (error as? StorageError)?.hasCode(in: [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_READONLY])
            == true
    }
}

extension StorageError {
    fileprivate func hasCode(in codes: [Int32]) -> Bool {
        guard case .sqlite(let code, _) = self else { return false }
        return codes.contains(code & 0xff)
    }
}

extension Database {
    var refusesReadsAndWrites: Bool {
        locked {
            guard
                refuses({
                    try execute("PRAGMA shrink_memory")
                    try execute("SELECT count(*) FROM sqlite_master")
                })
            else { return false }
            let refusesWrites = refuses { try execute("BEGIN IMMEDIATE") }
            if !refusesWrites { try? execute("ROLLBACK") }
            return refusesWrites
        }
    }

    private func refuses(_ work: () throws -> Void) -> Bool {
        do {
            try work()
            return false
        } catch let error as StorageError {
            return error.hasCode(in: [SQLITE_CORRUPT, SQLITE_NOTADB])
        } catch {
            return false
        }
    }
}

extension RecallDatabase {
    package static let secondLook: Duration = .seconds(2)

    package var failedSaves: Int { database.failedSaves.total }

    package var lastFailedSave: String { database.failedSaves.last }

    package func noteFailedSave(_ error: any Error) {
        database.failedSaves.note(error)
    }

    package static func isCorrupt(_ error: any Error) -> Bool { FailedSaves.isCorrupt(error) }

    package var isBroken: Bool { database.refusesReadsAndWrites }

    package func keepsFile(after error: any Error) -> Bool {
        BusyRetry.isBusy(error) || FailedSaves.meansDamage(error) && isBroken
    }

    package func canNoLongerSave(
        wait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        guard await refusesReadsAndWrites() else { return false }
        guard (try? await wait(Self.secondLook)) != nil else { return false }
        return await refusesReadsAndWrites()
    }

    private func refusesReadsAndWrites() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                continuation.resume(returning: isInPlace && database.refusesReadsAndWrites)
            }
        }
    }
}
