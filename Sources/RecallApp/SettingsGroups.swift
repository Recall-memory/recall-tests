import SwiftUI

struct SettingsGroup: Equatable {
    var title: String?
    var rows: [SettingsRow] = []
    var footer: String?

    var isEmpty: Bool { rows.isEmpty && footer == nil }
}

enum SettingsRow: Equatable {
    case entry(MenuEntry)
    case toggle(MenuButton, note: String?)
    case value(String, String)
    case updateChoice([MenuButton])

    var action: MenuAction? {
        switch self {
        case .toggle(let item, _), .entry(.button(let item)): item.action
        case .updateChoice(let items): items.first?.action
        default: nil
        }
    }

    static func group(_ entries: [MenuEntry]) -> [SettingsRow] {
        var rows: [SettingsRow] = []
        for entry in entries {
            switch entry {
            case .button(let item) where item.updateConsent != nil:
                if case .updateChoice(let items) = rows.last {
                    rows[rows.count - 1] = .updateChoice(items + [item])
                } else {
                    rows.append(.updateChoice([item]))
                }
            case .button(let item) where item.action.isSwitch:
                rows.append(.toggle(item, note: nil))
            case .info(let text):
                if case .toggle(let item, nil) = rows.last {
                    rows[rows.count - 1] = .toggle(item, note: text)
                } else {
                    rows.append(.entry(entry))
                }
            default:
                rows.append(.entry(entry))
            }
        }
        return rows
    }

    static func value(from line: String) -> SettingsRow? {
        guard let colon = line.range(of: ": "), colon.lowerBound > line.startIndex,
            line[..<colon.lowerBound].count <= 24
        else { return nil }
        return .value(
            String(line[..<colon.lowerBound]),
            String(line[colon.upperBound...]).capitalizedFirst
        )
    }
}

extension MenuEntry {
    var isDriveSwitch: Bool {
        if case .button(let item) = self { item.action == .toggleGoogleDrive } else { false }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension MenuAction {
    var isSwitch: Bool {
        switch self {
        case .control(.toggleMicrophone), .control(.toggleCallMode), .control(.toggleVisualRecord),
            .control(.toggleSteadySampling), .control(.toggleKeepUnreadAddressLocally),
            .toggleGoogleDrive, .toggleFullBackup, .toggleLocalServer, .toggleScreenImages:
            true
        default: false
        }
    }
}

extension SettingsSection {
    var tint: Color {
        switch self {
        case .general, .shortcuts, .storage, .developer: .gray
        case .recording: .red
        case .theme: .teal
        case .sound: .orange
        case .neverRecorded: .pink
        case .aiApps: .purple
        case .cloudApps: .cyan
        case .hiddenApps: .indigo
        case .permissions: .blue
        case .diagnostics: .green
        }
    }

    static let versionPrefixes = ["Running Recall ", "Recall "]

    func groups(_ entries: [MenuEntry]) -> [SettingsGroup] {
        let groups: [SettingsGroup] =
            switch self {
            case .general: Self.general(entries)
            case .recording: Self.recording(entries)
            case .sound: Self.split(entries) { $0 == .browserAudioSettings }
            case .aiApps:
                Self.split(entries) { $0 == .toggleScreenImages }
            case .shortcuts: Self.shortcuts(entries)
            case .diagnostics: Self.diagnostics(entries)
            case .hiddenApps, .cloudApps, .neverRecorded, .theme: []
            case .storage: Self.storage(entries)
            default: [SettingsGroup(rows: SettingsRow.group(entries))]
            }
        return groups.filter { !$0.isEmpty }
    }

    private static func storage(_ entries: [MenuEntry]) -> [SettingsGroup] {
        var groups = split(entries) {
            [.toggleFullBackup, .retryTurningOff, .leaveBackupCopy, .connectGoogleDrive]
                .contains($0)
        }
        groups[0].footer = [
            entries.contains { $0.isDriveSwitch } ? driveNote : nil,
            removalNote,
            removesTheBackup(entries) ? backupRemovalNote : nil,
        ].compactMap { $0 }.joined(separator: "\n\n")
        if groups.count > 1 { groups[1].title = "Back Up Everything" }
        return groups
    }

    private static func removesTheBackup(_ entries: [MenuEntry]) -> Bool {
        let actions = entries.compactMap { entry -> MenuAction? in
            if case .button(let button) = entry { button.action } else { nil }
        }
        let isWhole = entries.contains { if case .submenu = $0 { true } else { false } }
        return actions.contains(.retryTurningOff)
            || isWhole && actions.contains(.toggleFullBackup)
    }

    private static func general(_ entries: [MenuEntry]) -> [SettingsGroup] {
        guard case .info(let build)? = entries.first,
            let prefix = versionPrefixes.first(where: build.hasPrefix)
        else { return [SettingsGroup(rows: SettingsRow.group(entries))] }
        var group = SettingsGroup(rows: [.value("Version", String(build.dropFirst(prefix.count)))])
        let rest = Array(entries.dropFirst())
        let notes = rest.compactMap { entry -> String? in
            if case .info(let text) = entry { text } else { nil }
        }
        if !rest.isEmpty, notes.count == rest.count {
            group.footer = notes.joined(separator: " ")
        } else {
            group.rows += SettingsRow.group(rest)
        }
        return [group]
    }

    private static func recording(_ entries: [MenuEntry]) -> [SettingsGroup] {
        var main = SettingsGroup()
        var trials = SettingsGroup(title: "Trials")
        var windows: [SettingsRow] = []
        var plain: [MenuEntry] = []
        for entry in entries {
            switch entry {
            case .info(trialNotes): trials.footer = trialNotes
            case .info(let text) where text.hasPrefix(privateWindowsPrefix):
                windows.append(
                    .value(
                        "Private windows",
                        String(text.dropFirst(privateWindowsPrefix.count)).capitalizedFirst
                    )
                )
            default: plain.append(entry)
            }
        }
        for row in SettingsRow.group(plain) {
            guard case .toggle(let item, _) = row else {
                main.rows.append(row)
                continue
            }
            switch item.action {
            case .control(.toggleSteadySampling), .control(.toggleKeepUnreadAddressLocally):
                trials.rows.append(row)
            default: main.rows.append(row)
            }
        }
        main.rows += windows
        return [main, trials]
    }

    private static func split(
        _ entries: [MenuEntry],
        startsGroup: (MenuAction) -> Bool
    ) -> [SettingsGroup] {
        var groups = [SettingsGroup()]
        for row in SettingsRow.group(entries) {
            if let action = row.action, startsGroup(action) { groups.append(SettingsGroup()) }
            groups[groups.count - 1].rows.append(row)
        }
        return groups
    }

    static let shortcutNames = [
        "Pause": "Pause", "Call mode": "Call mode", "Context": "Copy context",
        "Pin": "Pin window", "Replay": "Replay", "Search": "Search",
    ]

    private static func shortcuts(_ entries: [MenuEntry]) -> [SettingsGroup] {
        let rows = SettingsRow.group(entries).map { row -> SettingsRow in
            guard case .entry(.info(let text)) = row,
                let (key, name) = shortcutNames.first(where: { text.hasPrefix($0.key + " ") })
            else { return row }
            let rest = String(text.dropFirst(key.count + 1))
            guard !rest.hasPrefix("Shortcut ") else { return row }
            return .value(name, symbols(rest) ?? rest.capitalizedFirst)
        }
        return [SettingsGroup(rows: rows)]
    }

    private static func symbols(_ text: String) -> String? {
        let parts = text.split(separator: "+").map(String.init)
        let known = ["ctrl": "⌃", "opt": "⌥", "shift": "⇧", "cmd": "⌘"]
        guard parts.count > 1, let key = parts.last, !key.contains(" "),
            parts.dropLast().allSatisfy({ known[$0] != nil })
        else { return nil }
        return parts.dropLast().compactMap { known[$0] }.joined()
            + (key == "SPACE" ? "Space" : key)
    }

    static let driveNote =
        "Keeping old recordings on Google Drive has ended. Recall sends none there any more. Until you turn this off, your time and space limits don’t apply: recordings, text and old database copies stay longer than you set, and the disk can fill up. Recordings that are only on Google Drive play only while you’re signed in to Google. The copies stay there if you delete the data folder or remove Recall. When you turn this off, Recall says how to delete them."

    static let removalNote =
        "To remove all history from this Mac, open the data folder. Close connected apps and stop other Recall commands. Choose Quit & Close AI Connections in the Recall menu, or Quit Recall if none are open. Once Recall quits, move the folder to the Trash. Other copies may remain."

    static let backupRemovalNote =
        "Back Up Everything keeps its own copy. To remove that too, turn it off first and wait until it’s off. Otherwise the copy stays on Google Drive, and Recall can’t remove it any more."

    static let privateWindowsPrefix = "Private windows "

    private static func diagnostics(_ entries: [MenuEntry]) -> [SettingsGroup] {
        let rows = SettingsRow.group(entries).map { row -> SettingsRow in
            guard case .entry(.info(let text)) = row else { return row }
            return SettingsRow.value(from: text) ?? row
        }
        return [SettingsGroup(rows: rows)]
    }
}
