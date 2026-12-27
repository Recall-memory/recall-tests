import Accessibility
import AppKit
import RecallCore
import RecallKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage {
    case remoteMCP
}

@MainActor
@Observable
final class SettingsModel {
    var section = SettingsSection.first {
        didSet {
            closePage()
            mark = nil
            if section != .shortcuts { quickSearchShortcut?.cancel() }
            if section != .aiApps { firstSearchExpanded = false }
        }
    }
    var firstSearchExpanded = false
    var isMoreOpen = false
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            matchIndex = 0
            mark = nil
        }
    }
    private(set) var matchIndex = 0
    private(set) var mark: SettingsMark?
    private(set) var searchRequests = 0
    var isTyping = false
    private(set) var page: SettingsPage?
    var remote: (any RemoteSetupModel)?
    @ObservationIgnored var pageChanged: @MainActor () -> Void = {}
    var cleaningUp: Bool { page == .remoteMCP && remote?.quitBlocked == true }
    var state = MenuState()
    var loginStatus = LoginItemStatus.notFound
    var permissions: PermissionReport?
    var receipt: String?
    var hiddenApps: [ActiveAppHide] = []
    var hiddenAppsUnavailable = false
    var neverRecorded: [ExclusionEntry]? = []
    var settingsFileIsMissing: Bool { ConfigFile.isGone(in: dataDirectory) }
    @ObservationIgnored var exclusionsInUse: @MainActor () -> ExclusionList? = { nil }
    private let dataDirectory: URL
    var hotKeys: [String] = []
    var quickSearchShortcut: QuickSearchShortcut?
    var contextRange: ContextRangeController?
    var meetings: MeetingController?
    var presentation = UUID()
    private let check: () -> PermissionReport
    private let login: LoginItem
    private let usage: () -> String?
    let storage: @Sendable () async throws -> StorageSnapshot
    var oldRecordings: (@Sendable () async throws -> OldRecordings)?
    let handle: (MenuAction) -> Void

    init(
        login: LoginItem = .system,
        check: @escaping () -> PermissionReport = Permissions.currentWithChosenApps,
        dataDirectory: URL,
        storage: (@Sendable () async throws -> StorageSnapshot)? = nil,
        usage: @escaping () -> String?,
        handle: @escaping (MenuAction) -> Void
    ) {
        self.dataDirectory = dataDirectory
        self.check = check
        self.login = login
        self.storage = storage ?? { try await StorageSnapshot.measure(in: dataDirectory) }
        self.usage = usage
        self.handle = handle
    }

    func present(_ section: SettingsSection, state: MenuState) {
        self.state = state
        presentation = UUID()
        query = ""
        self.section = section
        isMoreOpen = false
        firstSearchExpanded = section == .aiApps
        if firstSearchExpanded { mark = SettingsMark(item: .firstAnswer) }
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var matches: [SettingsItem] { SettingsItem.matching(query, in: shownItems) }

    var shownItems: [SettingsItem] { SettingsItem.all.filter { shows($0) } }

    private func shows(_ item: SettingsItem) -> Bool {
        switch item {
        case .remoteMCP: remote != nil
        case .ownWindows, .excludedApps, .excludedSites, .firstAnswer, .agentInstructions,
            .hiddenApps, .theme, .followTheDay, .storageSizes, .login,
            .accessibility, .screenRecording, .microphone, .recheckPermissions, .status:
            true
        case .privateWindows: state.recordsPrivateWindows != nil
        case .meetingNotes: meetings != nil
        case .quickSearch: quickSearchShortcut != nil
        case .timeMarker: contextRange != nil
        default:
            item.section.groups(entries(in: item.section)).flatMap(\.rows)
                .contains { SettingsItem(row: $0) == item }
        }
    }

    func focusSearch() {
        quickSearchShortcut?.cancel()
        searchRequests += 1
    }

    func moveMatch(_ step: Int) {
        let last = matches.count - 1
        guard last >= 0 else { return }
        matchIndex = min(max(matchIndex + step, 0), last)
    }

    func openMatch() {
        let found = matches
        guard found.indices.contains(matchIndex) else { return }
        open(found[matchIndex])
    }

    func open(_ item: SettingsItem) {
        if let index = matches.firstIndex(of: item) { matchIndex = index }
        if item == .remoteMCP, page == .remoteMCP { return }
        if section != item.section || page != nil { section = item.section }
        if item == .firstAnswer { firstSearchExpanded = true }
        mark = SettingsMark(item: item)
    }

    func openRemote() {
        guard let remote else { return }
        remote.setupFocused()
        guard page != .remoteMCP else { return }
        section = .cloudApps
        firstSearchExpanded = false
        page = .remoteMCP
        pageChanged()
    }

    func closePage() {
        guard page != nil else { return }
        page = nil
        remote?.setupClosed()
        pageChanged()
    }

    func focused() {
        if page == .remoteMCP { remote?.setupFocused() }
        refresh()
    }

    func refresh() {
        switch section {
        case .general:
            loginStatus = login.status
            if state.localUpdate != nil { handle(.checkLocalUpdate) }
        case .permissions: permissions = check()
        case .aiApps: receipt = usage()
        case .neverRecorded:
            neverRecorded = try? ConfigFile.exclusions(
                in: dataDirectory,
                inUse: exclusionsInUse()
            )
        case .hiddenApps:
            do {
                hiddenApps = try ConfigFile.load(dataDirectory: dataDirectory).claudeHidden
                    .activeAppHides()
                hiddenAppsUnavailable = false
            } catch {
                hiddenApps = []
                hiddenAppsUnavailable = true
            }
        default: break
        }
    }

    var shown: MenuState {
        var shown = state
        if let meetings { shown.meeting = meetings.status }
        return shown
    }

    var entries: [MenuEntry] { entries(in: section) }

    private func entries(in section: SettingsSection) -> [MenuEntry] {
        var snapshot = shown
        snapshot.claudeLine = receipt
        if quickSearchShortcut != nil { snapshot.searchHotKey = nil }
        var entries = section.entries(for: snapshot)
        if section == .shortcuts {
            entries += hotKeys.filter {
                !$0.hasPrefix("Search ") || quickSearchShortcut == nil && state.searchHotKey == nil
            }.map(
                MenuEntry.info
            )
        }
        return entries
    }

    var groups: [SettingsGroup] { section.groups(entries) }

    @ObservationIgnored var endGuide: @MainActor () -> Void = { PermissionGuide.shared.close() }

    func setLogin(_ enabled: Bool) {
        do {
            if try login.setEnabled(enabled) == .requiresApproval { endGuide() }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Recall could not change Open at Login."
            alert.runModal()
        }
        refresh()
    }
}

extension MenuButton {
    var updateConsent: UpdateConsent? {
        if case .setUpdateConsent(let consent) = action { consent } else { nil }
    }
}

struct SettingsView: View {
    @FocusState private var sidebarFocused: Bool
    @FocusState private var searchFocused: Bool
    @Bindable var model: SettingsModel
    var back: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            if !model.cleaningUp {
                GeometryReader { place in sidebar(height: place.size.height) }
                    .frame(width: PanelMetrics.sidebar)
                Divider().overlay(alignment: .top) {
                    PanelDragArea().frame(height: PanelMetrics.header)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(model.page == .remoteMCP ? "Remote MCP" : model.section.rawValue)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .allowsHitTesting(false)
                    .modifier(ThemeWords())
                    .padding(.leading, PanelMetrics.edge)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: PanelMetrics.header)
                    .background(PanelDragArea())
                    .zIndex(1)
                if model.page == nil {
                    Text(model.section.purpose(savesEveryWindow: model.state.videoShowsEveryWindow))
                        .foregroundStyle(.quiet)
                        .modifier(ThemeWords())
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, PanelMetrics.edge)
                        .padding(.top, -PanelMetrics.lift)
                        .padding(.bottom, PanelMetrics.edge)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .allowsHitTesting(false)
                        .background(PanelDragArea())
                }
                if model.page == .remoteMCP, let remote = model.remote {
                    RemoteAccessView(access: remote)
                        .scrollContentBackground(.hidden)
                        .contentMargins(.top, 0, for: .scrollContent)
                        .padding(.top, -PanelMetrics.lift)
                        .modifier(ThemeWords())
                        .modifier(ThemeRimSpace())
                } else {
                    pane
                }
            }
            .background(ThemePane())
        }
        .onChange(of: model.section) { model.refresh() }
        .onChange(of: model.page) { if model.page != nil { sidebarFocused = false } }
        .onChange(of: model.searchRequests) { searchFocused = true }
        .onChange(of: searchFocused) {
            model.isTyping = searchFocused
            if searchFocused { model.quickSearchShortcut?.cancel() }
        }
        .onChange(of: model.quickSearchShortcut?.listening) {
            if model.quickSearchShortcut?.listening == true { searchFocused = false }
        }
        .onAppear {
            guard model.isSearching, model.page == nil else { return }
            searchFocused = true
            Task { if model.isSearching, model.page == nil { searchFocused = true } }
        }
        .onDisappear { model.isTyping = false }
        .onChange(of: model.mark) {
            guard let item = model.mark?.item else { return }
            AccessibilityNotification.Announcement(
                "Showing \(item.title) in \(item.section.rawValue)"
            ).post()
        }
    }

    private func sidebar(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                if model.page != nil {
                    SettingsBackButton(
                        place: SettingsSection.cloudApps.rawValue,
                        action: model.closePage
                    )
                } else if let back {
                    SettingsBackButton.toSearch(back)
                }
                Spacer(minLength: 0)
            }
            .modifier(ThemeWords())
            .padding(.leading, PanelMetrics.tight)
            .frame(height: PanelMetrics.header)
            .background(PanelDragArea())
            SettingsSearchField(query: $model.query, focused: $searchFocused)
                .zIndex(1)
            if model.isSearching {
                SettingsSearchResults(model: model)
            } else {
                sections(height: height)
            }
        }
    }

    private func sections(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            List(
                selection: Binding<SettingsSection?>(
                    get: { model.section },
                    set: { if let section = $0 { model.section = section } }
                )
            ) {
                ForEach(SettingsSection.sidebar, id: \.self) { group in
                    Section {
                        ForEach(group) { section in
                            Label {
                                Text(section.rawValue).modifier(ThemeSidebarText())
                            } icon: {
                                SettingsIcon(section: section)
                            }
                            .font(.body)
                            .tag(section)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .environment(\.sidebarRowSize, .small)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
            .padding(.top, -PanelMetrics.tight * 2)
            .modifier(ThemeSidebarSpace(isShort: height < PanelPlaces.size.height))
            .accessibilityLabel("Settings sections")
            .focused($sidebarFocused)
            .onAppear { sidebarFocused = model.page == nil && !searchFocused }
        }
    }

    @ViewBuilder private var page: some View {
        if model.section == .theme {
            Form { ThemeSettings(mark: model.mark) }
        } else {
            form.modifier(ThemeWords())
        }
    }

    private var pane: some View {
        page
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
            .padding(.top, -PanelMetrics.lift)
            .modifier(ThemeRimSpace())
            .id(model.section)
            .id(model.presentation)
    }

    private var form: some View {
        Form {
            if model.section == .general, model.groups.isEmpty { Section { login } }
            if model.section == .shortcuts, let shortcut = model.quickSearchShortcut {
                Section {
                    QuickSearchShortcutRow(shortcut: shortcut).marked(.quickSearch, model.mark)
                }
            }
            if model.section == .permissions { permissionRows }
            if model.section == .storage {
                if let jump = model.state.dateJump, jump.asks {
                    DateJumpNote(
                        jump: jump,
                        isKept: !model.state.asksAboutDate,
                        isHeld: model.state.googleDrive?.isOn == true,
                        measure: model.oldRecordings,
                        handle: model.handle
                    )
                }
                StorageSummary(
                    measure: model.storage,
                    mark: model.mark,
                    limitNote: model.state.shownStorageLimitNote,
                    earlierNote: model.state.earlierRecordings?.text
                )
            }
            ForEach(Array(model.groups.enumerated()), id: \.offset) { index, group in
                section(group, first: index == 0)
                if index == 0, model.section == .sound, let meetings = model.meetings {
                    MeetingSettings(
                        controller: meetings,
                        manual: model.state.control.callMode,
                        caption: model.shown.meetingCaption,
                        mark: model.mark,
                        review: { model.handle(.reviewMeeting($0)) }
                    )
                }
                if index == 0, model.section == .recording {
                    if model.state.recordsPrivateWindows != nil {
                        RecordChoiceSettings(
                            state: model.state,
                            mark: model.mark,
                            handle: model.handle
                        )
                    }
                    OwnWindowSettings(choice: model.state.control.ownWindows, mark: model.mark) {
                        model.handle(.control(.recordOwnWindows($0)))
                    }
                    OwnWindowMoreSettings(
                        isOn: model.state.control.ownWindowsMore,
                        isAvailable: model.state.control.ownWindows != .off
                    ) {
                        model.handle(.control(.recordMoreOwnWindows($0)))
                    }
                }
            }
            if model.section == .shortcuts, let marker = model.contextRange {
                ContextRangeSettings(controller: marker, mark: model.mark)
            }
            if model.section == .aiApps {
                Section("Help with setup") {
                    firstSearch.marked(.firstAnswer, model.mark)
                    AgentInstructionsView().marked(.agentInstructions, model.mark)
                }
            }
            if model.section == .cloudApps, let remote = model.remote {
                CloudAppsSection(remote: remote, mark: model.mark, open: model.openRemote)
            }
            if model.section == .hiddenApps { HiddenAppsSection(model: model) }
            if model.section == .neverRecorded { NeverRecordedSection(model: model) }
        }
    }

    private func section(_ group: SettingsGroup, first: Bool) -> some View {
        Section {
            if first, model.section == .general { login }
            ForEach(lines(in: group, first: first)) { line in
                show(line.row).marked(line.item, model.mark)
            }
        } header: {
            if let title = group.title { Text(title) }
        } footer: {
            if let footer = group.footer { SettingsNote(footer) }
        }
    }

    private func lines(in group: SettingsGroup, first: Bool) -> [SettingsLine] {
        var used: Set<SettingsItem> = []
        return group.rows.enumerated().map { index, row in
            var item = SettingsItem(row: row)
            if model.section == .diagnostics { item = first && index == 0 ? .status : nil }
            if let found = item, !used.insert(found).inserted { item = nil }
            return SettingsLine(id: item.map(SettingsLine.ID.item) ?? .place(index), row: row)
        }
    }

    @ViewBuilder private func show(_ row: SettingsRow) -> some View {
        switch row {
        case .entry(.info(let text)):
            Text(verbatim: text)
                .foregroundStyle(.quiet)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .entry(.button(let item)):
            control(item).disabled(!item.isEnabled)
        case .toggle(let item, let note):
            toggle(item, note: note).disabled(!item.isEnabled)
        case .value(let name, let value):
            LabeledContent(name) {
                Text(verbatim: value)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .updateChoice(let items):
            updateChoice(items)
        case .entry(.submenu(let title, let entries)):
            SettingsMore(title: title, entries: entries, isOpen: $model.isMoreOpen)
        default: EmptyView()
        }
    }

    private var firstSearch: some View {
        let check = FirstSearchCheck(model.state)
        return DisclosureGroup(FirstSearchCheck.title, isExpanded: $model.firstSearchExpanded) {
            Text(check.local).fixedSize(horizontal: false, vertical: true)
            if let search = check.search { control(search) }
            if let client = check.client {
                Text(client)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var login: some View {
        Toggle(
            "Open at Login",
            isOn: Binding(
                get: { model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                set: { model.setLogin($0) }
            )
        )
        .disabled(model.loginStatus == .notFound)
        .marked(.login, model.mark)
        if model.loginStatus == .requiresApproval || model.loginStatus == .notFound {
            Text(LoginItem.describe(model.loginStatus))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var permissionRows: some View {
        if let permissions = model.permissions {
            Section {
                ForEach(OnboardingStep.steps(for: permissions)) { step in
                    LabeledContent {
                        Label {
                            Text(
                                step.isPartial
                                    ? OverrideWords.some : step.isDone ? "Granted" : "Not granted"
                            )
                        } icon: {
                            Image(
                                systemName: step.isComplete
                                    ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(ThemeInk(role: step.isComplete ? .good : .warning))
                            .accessibilityHidden(true)
                        }
                        if step.isComplete || !PermissionGuide.guided.contains(step.permission) {
                            Button("Review…") {
                                PermissionGuide.shared.open(step.permission)
                            }
                            .accessibilityLabel("Review \(step.title) in System Settings")
                        } else {
                            Button(step.buttonTitle) {
                                Task { await PermissionGuide.shared.begin(step.permission) }
                            }
                            .accessibilityLabel(
                                step.isPartial
                                    ? "Allow all apps, \(step.title)" : "Allow \(step.title)"
                            )
                        }
                    } label: {
                        Text(step.title)
                        Text(step.why)
                        if !step.isComplete, let note = step.note { Text(note) }
                    }
                    .marked(SettingsItem(permission: step.permission), model.mark)
                }
            }
        }
        Section {
            Button("Recheck Permissions") { model.refresh() }
                .marked(.recheckPermissions, model.mark)
        }
    }

    private func updateChoice(_ items: [MenuButton]) -> some View {
        let chosen = items.first(where: \.isChecked)?.updateConsent
        return Picker(
            "Updates",
            selection: Binding<UpdateConsent?>(
                get: { chosen },
                set: {
                    if let consent = $0, consent != chosen {
                        model.handle(.setUpdateConsent(consent))
                    }
                }
            )
        ) {
            ForEach(items, id: \.title) { item in
                Text(item.title).tag(item.updateConsent)
            }
        }
        .modifier(ThemeControl())
        .pickerStyle(.radioGroup)
    }

    private func toggle(_ item: MenuButton, note: String?) -> some View {
        Toggle(
            isOn: Binding(
                get: { item.isChecked },
                set: { if $0 != item.isChecked { model.handle(item.action) } }
            )
        ) {
            Text(item.title)
            if let note {
                Text(verbatim: note).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func control(_ item: MenuButton) -> some View {
        HStack {
            Button(item.title) { model.handle(item.action) }
            if let shortcut = item.shortcut {
                Spacer()
                Text(shortcut.symbols).foregroundStyle(.quiet)
            }
        }
    }
}

struct SettingsIcon: View {
    let section: SettingsSection

    var body: some View {
        Image(systemName: section.symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(
                section.tint.gradient,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

struct SettingsBackButton: View {
    let place: String
    var title: String?
    let action: () -> Void
    @State private var hovered = false

    static func toSearch(_ action: @escaping () -> Void) -> SettingsBackButton {
        SettingsBackButton(place: "Search", title: "Back to Search", action: action)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                    .frame(width: 20)
                Text(title ?? place).lineLimit(1)
            }
            .padding(.horizontal, 7)
            .frame(height: PanelMetrics.control)
            .background(
                .primary.opacity(hovered ? 0.07 : 0),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .padding(.horizontal, PanelMetrics.gap - PanelMetrics.tight)
            .frame(height: PanelMetrics.back)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Back to \(place) (Escape)")
        .accessibilityLabel("Back to \(place)")
        .accessibilityIdentifier(
            place == "Search" ? "recall.settings.search" : "recall.settings.back"
        )
    }
}

private struct AgentInstructionsView: View {
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(FirstSearchCheck.agentTitle).font(.headline)
                Spacer()
                Button("Save Instructions…") {
                    failed = false
                    saving = true
                }
            }
            Text(
                "Need help with setup? Attach this text file to a new chat. "
                    + "It contains no history or connection details."
            )
            .fixedSize(horizontal: false, vertical: true)
            if failed {
                Text("Couldn’t save the instructions. Try another folder.")
            }
        }
        .fileExporter(
            isPresented: $saving,
            item: FirstSearchCheck.agentInstructions,
            contentTypes: [.utf8PlainText],
            defaultFilename: "Recall setup.txt"
        ) { result in
            if case .failure = result { failed = true }
        }
    }
}
