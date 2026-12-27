import Foundation
import RecallCore
import RecallKit

struct ContextRangeStore {
    static let key = "contextRangeMarkingSince"
    static let onKey = "contextRangeIsOn"

    let defaults: UserDefaults?
    let log: (String) -> Void

    init(defaults: UserDefaults?, log: @escaping (String) -> Void) {
        self.defaults = defaults
        self.log = log
    }

    init(
        for folder: URL,
        normalFolder: URL = RecallConfig.defaultDataDirectory,
        defaults: UserDefaults?,
        log: @escaping (String) -> Void
    ) {
        let isNormal = TestHooks.sameFolder(folder, normalFolder)
        self.init(defaults: isNormal ? defaults : nil, log: log)
    }

    var start: Date? { defaults?.object(forKey: Self.key) as? Date }

    var isOn: Bool { defaults?.object(forKey: Self.onKey) as? Bool ?? false }

    func saveOn(_ on: Bool) {
        if on {
            defaults?.set(true, forKey: Self.onKey)
        } else {
            defaults?.removeObject(forKey: Self.onKey)
        }
    }

    func save(_ start: Date?) {
        guard let defaults else { return }
        if let start {
            defaults.set(start, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
        log(start == nil ? "marking off" : "marking on")
    }

    static func wasDeleted(since start: Date, lastDelete: Date?) -> Bool {
        guard let lastDelete else { return false }
        return lastDelete.addingTimeInterval(1) > start
    }
}
