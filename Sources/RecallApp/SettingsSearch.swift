import Accessibility
import Foundation
import RecallKit
import SwiftUI

@MainActor
final class SettingsMark: Equatable {
    let item: SettingsItem
    var isInView = false

    init(item: SettingsItem) { self.item = item }

    nonisolated static func == (one: SettingsMark, other: SettingsMark) -> Bool { one === other }
}

struct SettingsLine: Identifiable {
    enum ID: Hashable {
        case item(SettingsItem)
        case place(Int)
    }

    let id: ID
    let row: SettingsRow

    var item: SettingsItem? {
        if case .item(let item) = id { item } else { nil }
    }
}

enum SettingsItem: String, CaseIterable, Identifiable, Sendable {
    case screenVideo = "Save Screen Video"
    case privateWindows = "Private windows"
    case ownWindows = "Record Recall’s Own Windows"
    case steadySampling = "Steady Video Sampling"
    case unreadAddress = "Keep Browser Video Without an Address"
    case recordMicrophone = "Record Microphone"
    case systemAudio = "System Audio (Call Mode)"
    case meetingNotes = "Meeting notes"
    case browserAudio = "Review Unverified Browser Audio"
    case excludedApps = "Never record an app"
    case excludedSites = "Never record a website"
    case connectApps = "Manage Codex and Claude Desktop"
    case claudeCode = "Connect to Claude Code"
    case copyContext = "Copy Context for Claude"
    case screenImages = "Screen Images for AI Apps"
    case remoteMCP = "Remote MCP"
    case firstAnswer = "Check your first answer"
    case agentInstructions = "Instructions for your agent"
    case hiddenApps = "Add or remove a hidden app"
    case theme = "Theme"
    case followTheDay = "Follow the day"
    case quickSearch = "Quick Search shortcut"
    case otherShortcuts = "Other shortcuts"
    case timeMarker = "Context time marker"
    case storageSizes = "Database and media"
    case dataFolder = "Open Data Folder"
    case googleDrive = "Keep old video and audio on Google Drive"
    case driveSignIn = "Sign in to Google Drive again"
    case connectDrive = "Connect Google Drive"
    case privacyPolicy = "Privacy Policy"
    case fullBackup = "Back Up Everything to Google Drive"
    case oldMacsBackup = "Remove the Older Backup"
    case backUpNow = "Back Up Now"
    case restoreHistory = "Restore from Google Drive"
    case login = "Open at Login"
    case version = "Version"
    case updates = "Updates"
    case updateNow = "Update Now"
    case cancelUpdate = "Cancel Update"
    case checkUpdates = "Check for Updates"
    case localUpdates = "Check for Local Updates"
    case accessibility = "Accessibility"
    case screenRecording = "Screen & System Audio Recording"
    case microphone = "Microphone"
    case recheckPermissions = "Recheck Permissions"
    case requestPermissions = "Request Missing Permissions"
    case status = "Recording status"
    case localServer = "Local Server"

    static let all = SettingsSection.sidebar.flatMap { $0 }.flatMap { section in
        allCases.filter { $0.section == section }
    }

    var id: Self { self }
    var title: String { rawValue }

    var section: SettingsSection {
        switch self {
        case .screenVideo, .privateWindows, .ownWindows, .steadySampling, .unreadAddress:
            .recording
        case .recordMicrophone, .systemAudio, .meetingNotes, .browserAudio: .sound
        case .connectApps, .claudeCode, .copyContext, .screenImages, .firstAnswer,
            .agentInstructions:
            .aiApps
        case .excludedApps, .excludedSites: .neverRecorded
        case .remoteMCP: .cloudApps
        case .hiddenApps: .hiddenApps
        case .theme, .followTheDay: .theme
        case .quickSearch, .otherShortcuts, .timeMarker: .shortcuts
        case .storageSizes, .dataFolder, .googleDrive, .driveSignIn, .connectDrive, .fullBackup,
            .oldMacsBackup, .backUpNow, .restoreHistory, .privacyPolicy:
            .storage
        case .login, .version, .updates, .updateNow, .cancelUpdate, .checkUpdates, .localUpdates:
            .general
        case .accessibility, .screenRecording, .microphone, .recheckPermissions,
            .requestPermissions:
            .permissions
        case .status: .diagnostics
        case .localServer: .developer
        }
    }

    var words: String {
        switch self {
        case .screenVideo: "picture pictures screenshot screenshots movie display pixels"
        case .privateWindows: "incognito inprivate browsing browser secret"
        case .ownWindows: "itself self marking"
        case .steadySampling:
            "every second battery energy disk frames pictures screenshots pointer trial"
        case .unreadAddress: "url site website incognito excluded trial"
        case .recordMicrophone: "mic voice talk speech transcript mute listening"
        case .systemAudio: "speaker speakers sound music computer meeting"
        case .meetingNotes: "zoom teams microsoft webex call calls mic microphone transcript"
        case .browserAudio: "sound chrome safari website"
        case .excludedApps:
            "exclude excluded block blacklist ignore skip leave out private password"
        case .excludedSites:
            "exclude excluded block blacklist ignore skip leave out site web bank host domain"
        case .connectApps: "openai anthropic mcp connect assistant agent"
        case .claudeCode: "anthropic mcp terminal assistant agent"
        case .copyContext: "clipboard paste prompt"
        case .screenImages: "picture pictures screenshot screenshots share mcp"
        case .remoteMCP:
            "cloud grok xai web online internet phone iphone server url tailscale funnel connector pairing access public revoke stop"
        case .firstAnswer: "test try help setup guide"
        case .agentInstructions: "help setup save guide"
        case .hiddenApps: "exclude hide block privacy private secret apps"
        case .theme:
            "color colors look appearance dark light mode wallpaper glass design background "
                + WindowTheme.words
        case .followTheDay: "theme color time sunrise night"
        case .quickSearch: "hotkey keyboard key keys option f"
        case .otherShortcuts: "hotkey keyboard key keys pause replay pin"
        case .timeMarker: "fn globe function key mark marking range"
        case .storageSizes: "space full size gb disk free video audio"
        case .dataFolder:
            "delete erase remove clear reset everything all history files location finder"
        case .googleDrive: "backup archive cloud old"
        case .driveSignIn: "backup account"
        case .connectDrive:
            "full backup back up everything cloud copy recovery code new mac transfer migrate move lost stolen"
        case .privacyPolicy: "google drive data terms website"
        case .oldMacsBackup: "delete old mac previous restored cloud"
        case .fullBackup:
            "full backup cloud copy recovery code new mac transfer migrate move lost stolen database text"
        case .backUpNow: "full backup copy send upload"
        case .restoreHistory: "recover recovery code backup new mac transfer migrate move"
        case .login: "startup start launch automatically boot"
        case .version: "about build number update new release"
        case .updates: "automatic automatically upgrade new release install"
        case .updateNow: "upgrade new version release install"
        case .cancelUpdate: "stop"
        case .checkUpdates: "upgrade new version release"
        case .localUpdates: "files verify"
        case .accessibility: "permission allow access read text"
        case .screenRecording: "permission allow access video sound"
        case .microphone: "mic voice talk speech permission allow access"
        case .recheckPermissions: "access refresh"
        case .requestPermissions: "access allow grant"
        case .status:
            "error errors broken problem problems working wrong fix diagnostics health today"
        case .localServer: "api http rest script scripts port localhost advanced token"
        }
    }

    init?(row: SettingsRow) {
        switch row {
        case .value("Version", _): self = .version
        case .value("Private windows", _): self = .privateWindows
        case .value(let name, _) where SettingsSection.shortcutNames.values.contains(name):
            self = .otherShortcuts
        case .updateChoice: self = .updates
        default:
            guard let item = row.action.flatMap(Self.init(action:)) else { return nil }
            self = item
        }
    }

    private init?(action: MenuAction) {
        switch action {
        case .control(.toggleVisualRecord): self = .screenVideo
        case .control(.toggleSteadySampling): self = .steadySampling
        case .control(.toggleKeepUnreadAddressLocally): self = .unreadAddress
        case .control(.toggleMicrophone): self = .recordMicrophone
        case .control(.toggleCallMode): self = .systemAudio
        case .browserAudioSettings: self = .browserAudio
        case .openAIApps: self = .connectApps
        case .connectClaude: self = .claudeCode
        case .copyContext: self = .copyContext
        case .toggleScreenImages: self = .screenImages
        case .openDataFolder: self = .dataFolder
        case .toggleGoogleDrive: self = .googleDrive
        case .signInToGoogleDrive: self = .driveSignIn
        case .connectGoogleDrive: self = .connectDrive
        case .openPrivacyPolicy: self = .privacyPolicy
        case .toggleFullBackup, .retryTurningOff, .leaveBackupCopy: self = .fullBackup
        case .removeOldMacsBackup: self = .oldMacsBackup
        case .backUpNow: self = .backUpNow
        case .restoreFromDrive: self = .restoreHistory
        case .setUpdateConsent: self = .updates
        case .updateNow, .updateAppNow: self = .updateNow
        case .cancelAppUpdate: self = .cancelUpdate
        case .checkForUpdates: self = .checkUpdates
        case .checkLocalUpdate: self = .localUpdates
        case .requestPermissions: self = .requestPermissions
        case .toggleLocalServer: self = .localServer
        default: return nil
        }
    }

    init(permission: Permission) {
        self =
            switch permission {
            case .accessibility: .accessibility
            case .screenRecording: .screenRecording
            case .microphone: .microphone
            }
    }

    private static let fillers: Set<String> = [
        "a", "an", "the", "my", "how", "do", "i", "to", "is", "it", "of", "in", "on", "for", "can",
        "with", "where", "what", "change", "turn", "off", "stop", "disable", "enable", "and",
    ]

    static func matching(_ query: String, in items: [SettingsItem]) -> [SettingsItem] {
        let typed = tokens(query)
        let useful = typed.filter { !fillers.contains($0) }
        let wanted = useful.isEmpty ? typed : useful
        guard !wanted.isEmpty else { return [] }
        let ranked = items.compactMap { item -> (SettingsItem, Int)? in
            let places = [item.title, item.words, item.section.rawValue].map(tokens)
            var rank = 0
            for word in wanted {
                guard
                    let place = places.firstIndex(where: { $0.contains { $0.hasPrefix(word) } })
                else { return nil }
                rank = max(rank, place)
            }
            return (item, rank)
        }
        return (0..<3).flatMap { rank in ranked.filter { $0.1 == rank }.map(\.0) }
    }

    private static func tokens(_ text: String) -> [String] {
        text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        )
        .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

struct SettingsSearchField: View {
    @Environment(\.glass) private var glass
    @Binding var query: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(glass.quiet)
                .accessibilityHidden(true)
            ThemeField(title: "Search Settings", text: $query, isFocused: focused.wrappedValue)
                .textFieldStyle(.plain)
                .focused(focused)
                .accessibilityLabel("Search Settings")
                .accessibilityIdentifier("recall.settings.find")
            if !query.isEmpty {
                Button {
                    query = ""
                    focused.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(glass.quiet)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 7)
        .frame(height: PanelMetrics.control)
        .background(
            Color(nsColor: .textBackgroundColor),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    focused.wrappedValue
                        ? Color(nsColor: .keyboardFocusIndicatorColor)
                        : Color(nsColor: .separatorColor),
                    lineWidth: focused.wrappedValue ? 2 : 1
                )
        }
        .contentShape(Rectangle())
        .onTapGesture { focused.wrappedValue = true }
        .help("Search Settings (⌘F)")
        .padding(.horizontal, 10)
        .padding(.bottom, PanelMetrics.tight)
    }
}

struct SettingsSearchResults: View {
    @Environment(\.glass) private var glass
    let model: SettingsModel

    var body: some View {
        let matches = model.matches
        Group {
            if matches.isEmpty {
                Text("No settings match “\(model.query)”")
                    .foregroundStyle(glass.quiet)
                    .multilineTextAlignment(.center)
                    .padding(PanelMetrics.edge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(matches.enumerated()), id: \.element) { index, item in
                                SettingsMatchRow(item: item, selected: index == model.matchIndex) {
                                    model.open(item)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, PanelMetrics.tight)
                    }
                    .modifier(ThemeRimSpace())
                    .onChange(of: model.matchIndex) {
                        guard matches.indices.contains(model.matchIndex) else { return }
                        reader.scrollTo(matches[model.matchIndex])
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Matching settings")
        .task(id: model.query) {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.Announcement(Self.summary(matches)).post()
        }
        .onChange(of: model.matchIndex) {
            guard matches.indices.contains(model.matchIndex) else { return }
            let item = matches[model.matchIndex]
            AccessibilityNotification.Announcement("\(item.title), \(item.section.rawValue)").post()
        }
    }

    static func summary(_ matches: [SettingsItem]) -> String {
        guard let first = matches.first else { return "No matching settings" }
        let count = matches.count == 1 ? "1 setting" : "\(matches.count) settings"
        return "\(count). \(first.title), \(first.section.rawValue)"
    }
}

private struct SettingsMatchRow: View {
    @Environment(\.glass) private var glass
    let item: SettingsItem
    let selected: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 8) {
                SettingsIcon(section: item.section)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .foregroundStyle(
                            selected
                                ? Color(nsColor: .alternateSelectedControlTextColor)
                                : glass.map { GlassLook.color($0.text) } ?? .primary
                        )
                        .fixedSize(horizontal: false, vertical: true)
                    Text(item.section.rawValue)
                        .font(.subheadline)
                        .foregroundStyle(
                            selected
                                ? Color(nsColor: .alternateSelectedControlTextColor).opacity(0.85)
                                : glass.map { GlassLook.color($0.smallText) } ?? .secondary
                        )
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                selected ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item)
        .accessibilityLabel("\(item.title), \(item.section.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    func marked(_ item: SettingsItem?, _ mark: SettingsMark?) -> some View {
        background {
            if let mark, mark.item == item {
                ZStack {
                    BringIntoView(mark: mark)
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ThemeFill(plain: 0.18))
                        .strokeBorder(ThemeInk(role: .accent), lineWidth: 1.5)
                        .padding(.horizontal, -7)
                        .padding(.vertical, -5)
                }
                .accessibilityHidden(true)
            }
        }
    }
}
