import Foundation
import RecallKeychain
import RecallKit
import RecallServer
import RecallStorage
import os

final class MCPSession: Sendable {
    let drain: MCPDrain
    private let dataDirectory: URL
    private let lease: OSAllocatedUnfairLock<SessionLease?>
    private let keyRefused = OSAllocatedUnfairLock(initialState: false)

    init(dataDirectory: URL, finish: @escaping @Sendable () -> Void) {
        let lease = OSAllocatedUnfairLock(initialState: SessionLease?.none)
        self.dataDirectory = dataDirectory
        self.lease = lease
        drain = MCPDrain {
            lease.withLock { $0 }?.end()
            finish()
        }
    }

    func register() throws {
        let new = try RecallSessions.register(.mcp, in: dataDirectory)
        let old = lease.withLock { current in
            defer { current = new }
            return current
        }
        old?.end()
        new.onStop { [weak drain] stop in
            SessionLines.say("mcp", SessionLines.closing(stop))
            drain?.stop(grace: SessionStop.grace)
        }
    }

    func end() { lease.withLock { $0 }?.end() }

    private var isListed: Bool {
        guard let id = lease.withLock({ $0?.record.id }) else { return false }
        return RecallSessions.live(in: dataDirectory).contains { $0.id == id }
    }

    private var isClear: Bool {
        RecallSessions.activeStop(in: dataDirectory) == nil
            && MissingHistory(in: dataDirectory) == .nothingRecorded
    }

    private var hasContent: Bool {
        let file = dataDirectory.appendingPathComponent(RecallDatabase.fileName).path
        let size = (try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber
        return (size?.intValue ?? 0) > 0
    }

    func lateQueries(
        keyStore: KeyStore & Sendable = KeychainKeyStore(allowsInteraction: false)
    ) -> RecallQueries? {
        guard !keyRefused.withLock({ $0 }), hasContent, isClear,
            isListed || (try? register()) != nil
        else { return nil }
        let opened: RecallDatabase?
        do {
            opened = try RecallDatabase.openForClaude(
                in: dataDirectory,
                keyStore: keyStore,
                needsHistory: true,
                isAutomatic: true,
                upgrade: PromptSubmitHookCommand.upgrade
            )
        } catch StorageError.keychain {
            keyRefused.withLock { $0 = true }
            return nil
        } catch {
            return nil
        }
        guard let database = opened, (try? database.holdsNothing()) == false, isListed, isClear
        else { return nil }
        return ServerSetup.queries(
            of: database,
            dataDirectory: dataDirectory,
            keyStore: keyStore,
            hidingFromClaude: true
        )
    }
}
