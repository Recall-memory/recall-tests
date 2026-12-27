import Foundation
import RecallAudio
import RecallCore
import RecallStorage
import os

package final class CommandSettings: Sendable {
    private let directory: URL
    private let list: LiveExclusions
    private let turn = NSLock()
    private let read = OSAllocatedUnfairLock<[FileStamp]?>(initialState: nil)

    package init(directory: URL, list: LiveExclusions) {
        self.directory = directory
        self.list = list
    }

    var isCurrent: Bool {
        guard let now = ConfigFile.stamps(in: directory) else { return false }
        return now == read.withLock { $0 }
    }

    package func refresh() throws {
        turn.lock()
        defer { turn.unlock() }
        guard !isCurrent else { return }
        let stamp = ConfigFile.stamps(in: directory)
        let saved = try ConfigFile.loadKeeping(list.current, dataDirectory: directory).exclusions
        let inUse = list.current
        if saved.bundleIDs != inUse.bundleIDs || saved.hosts != inUse.hosts {
            list.replace(bundleIDs: saved.bundleIDs, hosts: saved.hosts)
        }
        if inUse.recordsPrivateWindows, !saved.recordsPrivateWindows {
            list.leavePrivateWindowsOut()
        }
        let isSettled = stamp == ConfigFile.stamps(in: directory)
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
    static func stamps(in dataDirectory: URL) -> [FileStamp]? {
        let files = [url(in: dataDirectory), RecordChoiceFile.url(in: dataDirectory)]
        let stamps = files.compactMap(stamp)
        return stamps.count == files.count ? stamps : nil
    }

    static func stamp(of file: URL) -> FileStamp? {
        var info = stat()
        guard stat(file.path, &info) == 0 else {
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
