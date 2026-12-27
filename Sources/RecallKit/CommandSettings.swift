import Foundation
import RecallAudio
import RecallCore
import RecallStorage
import os

package final class CommandSettings: Sendable {
    private let directory: URL
    private let list: LiveExclusions
    private let turn = NSLock()
    private let read = OSAllocatedUnfairLock<FileStamp?>(initialState: nil)

    package init(directory: URL, list: LiveExclusions) {
        self.directory = directory
        self.list = list
    }

    var isCurrent: Bool {
        guard let now = ConfigFile.stamp(in: directory) else { return false }
        return now == read.withLock { $0 }
    }

    package func refresh() throws {
        turn.lock()
        defer { turn.unlock() }
        guard !isCurrent else { return }
        let stamp = ConfigFile.stamp(in: directory)
        let saved = try ConfigFile.loadKeeping(list.current, dataDirectory: directory).exclusions
        let inUse = list.current
        if saved.bundleIDs != inUse.bundleIDs || saved.hosts != inUse.hosts {
            list.replace(bundleIDs: saved.bundleIDs, hosts: saved.hosts)
        }
        let isSettled = stamp == ConfigFile.stamp(in: directory)
        read.withLock { $0 = isSettled ? stamp : nil }
    }

    package func checking(_ rules: @escaping SilencedApps) -> SilencedApps {
        { [self] in
            do {
                try refresh()
            } catch {
                return AudioSilence(bundleIDs: [], everything: true)
            }
            return await rules()
        }
    }
}

extension ConfigFile {
    static func stamp(in dataDirectory: URL) -> FileStamp? {
        var info = stat()
        guard stat(url(in: dataDirectory).path, &info) == 0 else {
            return errno == ENOENT ? .missing : nil
        }
        return .of(info)
    }

    static func loadKeeping(
        _ inUse: ExclusionList,
        dataDirectory: URL
    ) throws -> RecallConfig {
        let config = try load(dataDirectory: dataDirectory)
        if !exists(in: dataDirectory) {
            try requireNothingLost(from: url(in: dataDirectory), inUse: inUse)
        }
        return config
    }
}

extension CaptureContext {
    package static func forCommand(
        in directory: URL,
        mediaFiles: LazyMediaFiles,
        opening open: () throws -> RecallDatabase
    ) throws -> CaptureContext {
        let before = try ConfigFile.load(dataDirectory: directory)
        let database = try open()
        return CaptureContext(
            config: try ConfigFile.loadKeeping(before.exclusions, dataDirectory: directory),
            hardware: HardwareTier.current(),
            database: database,
            mediaFiles: mediaFiles
        )
    }
}
