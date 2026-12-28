import Foundation
import RecallCore
import SQLCipher

extension VideoStore {
    package func leavingOut(
        _ exclusions: ExclusionList,
        needsPage: Bool,
        shownCopies: WindowCopyRange?
    ) -> VideoStore {
        VideoStore(
            database: database,
            hidden: hidden,
            coverage: coverage,
            provesApp: provesApp,
            leavesOutEmptied: leavesOutEmptied,
            exclusions: exclusions,
            needsPage: needsPage,
            shownCopies: shownCopies
        )
    }

    func excludedSQL(_ exclusions: ExclusionList) throws -> String {
        let at = "frames.captured_at"
        let allowance = PendingMediaRows.momentLinkAllowance
        let leavesOut = try ExcludedFunction.sql(exclusions, table: "x.")
        let nearby = "coalesce(x.updated_at, x.timestamp) >= \(at) - \(allowance) AND \(leavesOut)"
        func inFront(_ time: String) -> String {
            """
            NOT EXISTS (SELECT 1 FROM (SELECT bundle_id, window_title, url FROM moments
                WHERE timestamp <= \(time) AND \(MomentStore.originalSQL("moments."))
                ORDER BY timestamp DESC LIMIT 1) AS x WHERE \(leavesOut))
            """
        }
        var copies = hidden
        copies.windowCopies = shownCopies
        let copyIsShown = HiddenFunction.copyIsShownSQL(copies, table: "c.") ?? "0"
        let known = """
            NOT EXISTS (SELECT 1 FROM moments AS c
                WHERE c.rowid = frames.moment_rowid AND c.bundle_id = '\(OwnApp.bundleID)'
                    AND NOT \(copyIsShown))
            AND NOT EXISTS (SELECT 1 FROM moments AS x
                WHERE x.rowid = frames.moment_rowid AND \(leavesOut))
            AND NOT EXISTS (SELECT 1 FROM moments AS x
                WHERE x.timestamp BETWEEN \(at) - \(MomentStore.onScreenLimit) AND \(at) + \(allowance)
                    AND \(nearby))
            AND \(inFront(at)) AND \(inFront("\(at) - \(allowance)"))
            """
        guard needsPage else { return known }
        return
            "EXISTS (SELECT 1 FROM moments AS p WHERE p.rowid = frames.moment_rowid) AND \(known)"
    }
}

enum ExcludedFunction {
    static let name = "recall_leaves_out"

    private static let cache = ExclusionCache()

    static func sql(_ exclusions: ExclusionList, table: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let rules = String(decoding: try encoder.encode(exclusions), as: UTF8.self)
        let quoted = rules.replacingOccurrences(of: "'", with: "''")
        return "\(name)('\(quoted)', \(table)bundle_id, \(table)window_title, \(table)url)"
    }

    static func register(on handle: OpaquePointer) -> Int32 {
        sqlite3_create_function_v2(
            handle,
            name,
            4,
            SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            nil,
            { context, count, values in
                guard let values, count == 4,
                    let rules = ExcludedFunction.text(values[0]),
                    let exclusions = ExcludedFunction.cache.exclusions(for: rules)
                else {
                    sqlite3_result_int(context, 1)
                    return
                }
                let bundleID = ExcludedFunction.text(values[1]) ?? ""
                let isShown =
                    !exclusions.leavesOutOfVideo(bundleID: bundleID)
                    && exclusions.exclusionReason(
                        bundleID: bundleID,
                        windowTitle: ExcludedFunction.text(values[2]) ?? "",
                        url: ExcludedFunction.text(values[3])
                    ) == nil
                sqlite3_result_int(context, isShown ? 0 : 1)
            },
            nil,
            nil,
            nil
        )
    }

    private static func text(_ value: OpaquePointer?) -> String? {
        guard let bytes = sqlite3_value_text(value) else { return nil }
        return String(cString: bytes)
    }
}

private final class ExclusionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (rules: String, exclusions: ExclusionList)?

    func exclusions(for rules: String) -> ExclusionList? {
        lock.withLock {
            if let last, last.rules == rules { return last.exclusions }
            let data = Data(rules.utf8)
            guard let read = try? JSONDecoder().decode(ExclusionList.self, from: data) else {
                return nil
            }
            last = (rules, read)
            return read
        }
    }
}
