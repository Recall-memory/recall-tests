import Darwin
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallStorage

@MainActor
enum NewInstall {
    private static let files = [
        OnboardingRecord.fileName, RecordingControl.fileName, RecallDatabase.fileName,
        UserSettings.fileName, SettingsFileMark.fileName, "media",
    ]

    @discardableResult
    static func prepare(
        _ controller: AppController,
        record: OnboardingRecord?,
        loginItem: LoginItem = .system,
        legacyFolder: URL = RecallConfig.legacyDataDirectory(
            home: FileManager.default.homeDirectoryForCurrentUser
        ),
        isTest: Bool = NewInstall.isTest()
    ) -> Bool {
        let folder = controller.control.dataDirectory
        let isNew = !isTest && record == nil && isUnused(folder) && isUnused(legacyFolder)
        let pauseSaved = controller.pauseIfFirstLaunch(record: record)
        if isNew, pauseSaved, state(of: controller.control.fileURL) == .present {
            loginItem.enableByDefault()
        }
        return pauseSaved
    }

    static func isTest(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        marked: Bool = VerificationLaunch.marked
    ) -> Bool {
        marked
            || [
                DataDirectory.environmentKey, KeychainKeyStore.environmentKey,
                TestHooks.environmentKey,
            ].contains { environment[$0] != nil }
    }

    private enum FileState { case missing, present, unknown }

    private static func isUnused(_ folder: URL) -> Bool {
        var info = stat()
        if lstat(folder.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR { return false }
        return files.allSatisfy { state(of: folder.appendingPathComponent($0)) == .missing }
    }

    private static func state(of file: URL) -> FileState {
        var info = stat()
        if lstat(file.path, &info) == 0 { return .present }
        return errno == ENOENT ? .missing : .unknown
    }
}
