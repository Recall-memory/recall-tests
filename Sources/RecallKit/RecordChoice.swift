import Foundation
import RecallCore
import RecallStorage
import os

package enum RecordChoice: String, Codable, Sendable {
    case everyWindow
    case privateWindowsLeftOut
    case notChosen
}

package enum RecordChoiceFile {
    package static let fileName = "record-choice.json"

    private struct Saved: Codable {
        var choice: RecordChoice
    }

    private static let held = OSAllocatedUnfairLock(initialState: [String: RecordChoice]())

    package static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    private static func key(_ directory: URL) -> String {
        url(in: directory).standardizedFileURL.path
    }

    package static func read(in directory: URL) -> RecordChoice? {
        held.withLock { $0[key(directory)] } ?? stored(in: directory)
    }

    static func stored(in directory: URL) -> RecordChoice? {
        do {
            guard let data = try ConfigFile.read(url(in: directory)) else { return nil }
            return try JSONDecoder().decode(Saved.self, from: data).choice
        } catch {
            return .privateWindowsLeftOut
        }
    }

    struct Seen: Equatable {
        var file: FileStamp?
        var held: RecordChoice?
    }

    static func seen(in directory: URL) -> Seen {
        Seen(
            file: ConfigFile.stamp(of: url(in: directory)),
            held: held.withLock { $0[key(directory)] }
        )
    }

    package static func save(_ choice: RecordChoice, in directory: URL) throws {
        if choice == .privateWindowsLeftOut {
            held.withLock { $0[key(directory)] = choice }
        }
        do {
            try write(choice, in: directory)
        } catch {
            guard choice == .privateWindowsLeftOut, empty(in: directory) else { throw error }
        }
        held.withLock { $0[key(directory)] = nil }
    }

    private static func write(_ choice: RecordChoice, in directory: URL) throws {
        let file = url(in: directory)
        try JSONEncoder().encode(Saved(choice: choice)).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try? DurableFile.sync(file)
        try? DurableFile.sync(directory)
        guard stored(in: directory) == choice else {
            throw ConfigFile.BrowserAudio.Failure.unsafeFile
        }
    }

    private static func empty(in directory: URL) -> Bool {
        if stored(in: directory) == .privateWindowsLeftOut { return true }
        let path = url(in: directory).path
        let flags = O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC
        let descriptor = open(path, flags, 0o600)
        guard descriptor >= 0 else {
            unlink(path)
            return false
        }
        fsync(descriptor)
        close(descriptor)
        return stored(in: directory) == .privateWindowsLeftOut
    }

    package static func finish(in directory: URL, waitingUpTo wait: TimeInterval = 0.25) throws {
        guard choseToLeaveOut(in: directory) else { return }
        try ConfigFile.leavePrivateWindowsOut(in: directory, waitingUpTo: wait)
    }

    private static func choseToLeaveOut(in directory: URL) -> Bool {
        if let choice = held.withLock({ $0[key(directory)] }) {
            return choice == .privateWindowsLeftOut
        }
        guard let data = try? ConfigFile.read(url(in: directory)) else { return false }
        let saved = try? JSONDecoder().decode(Saved.self, from: data)
        return data.isEmpty || saved?.choice == .privateWindowsLeftOut
    }

    package static func putBack(_ choice: RecordChoice?, in directory: URL) {
        if let choice {
            if (try? save(choice, in: directory)) != nil { return }
        } else if unlink(url(in: directory).path) == 0 {
            return
        }
        held.withLock { $0[key(directory)] = choice ?? .notChosen }
    }

    static func applied(to state: RecordingState, in directory: URL) -> RecordingState {
        guard state.visualTrial.saveEveryWindow, read(in: directory) != .everyWindow else {
            return state
        }
        var state = state
        state.visualTrial.saveEveryWindow = false
        return state
    }

    static func apply(to config: inout RecallConfig, in directory: URL) {
        guard config.exclusions.recordsPrivateWindows,
            read(in: directory) == .privateWindowsLeftOut
        else { return }
        config.exclusions.recordsPrivateWindows = false
    }
}
