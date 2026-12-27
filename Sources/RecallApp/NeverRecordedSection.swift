import RecallCore
import SwiftUI

struct NeverRecordedSection: View {
    let model: SettingsModel
    var running: @MainActor () -> [FrontApp] = FrontApp.running
    @State private var choosing = false
    @State private var site = ""
    @State private var appProblem: String?
    @State private var problem: String?
    @State private var removing: ExclusionEntry?

    static let scope =
        "Changes count from now on. What’s already saved stays, and connected AI apps can still read it. To keep an app’s saved screens from them, choose Always for it in Hidden from AI. Your microphone can still hear sound from these apps through the speakers. Recall can miss a website if it can’t read the browser’s address."

    static let websitesInVideo =
        "These websites are still in the video while they’re open. Recall doesn’t save the page’s text, and AI apps get neither text nor pictures of it from Recall, as far as it recognizes the website. To keep one out of the video, pause first or leave out the whole browser."

    static let ownList = "Password apps, banks and similar websites. They can’t be removed."

    static let ownListInVideo =
        "Never recorded: password apps and the macOS password prompt. Only their text is left out: some banks and health sites. They can’t be removed."

    private var everyWindow: Bool { model.state.videoShowsEveryWindow }

    static let missing =
        "The settings file, config.json, is missing from the data folder. Your settings still count until you quit Recall, but you can’t change them and AI apps get no answers. Put the file back before you quit Recall. An older copy may miss your latest choices, and AI apps follow it at once. So first close your AI apps and any apps and websites you excluded. Then check Never Recorded, Hidden from AI and any limits you set by hand. If you hid an app for a set time after that copy was made, choose Always for it. Without the file, Recall doesn’t record the next time you open it."

    static func unreadable(isMissing: Bool, isRunning: Bool, state: MenuState) -> String {
        guard isMissing else { return "Check config.json in the data folder." }
        if isRunning { return missing }
        if state.databaseLost { return MenuState.databaseChanged }
        return state.settingsAreLost ? LostSettings.message : LostSettings.advice
    }

    static func unreadable(_ model: SettingsModel) -> String {
        unreadable(
            isMissing: model.settingsFileIsMissing,
            isRunning: model.exclusionsInUse() != nil,
            state: model.state
        )
    }

    var body: some View {
        if let entries = model.neverRecorded {
            Section(everyWindow ? "Apps never recorded" : "Apps") {
                rows(entries.filter(\.isApp), empty: "No apps added")
                add(entries).marked(.excludedApps, model.mark)
                if let appProblem { Text(appProblem).foregroundStyle(.quiet) }
            }
            Section {
                rows(entries.filter { !$0.isApp }, empty: "No websites added")
                HStack {
                    TextField("Website", text: $site, prompt: Text("example.com"))
                        .onSubmit(addSite)
                        .accessibilityIdentifier("recall.settings.never.site")
                    Button("Add", action: addSite)
                        .disabled(site.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Add website")
                }
                .marked(.excludedSites, model.mark)
                if let problem { Text(problem).foregroundStyle(.quiet) }
            } header: {
                Text(everyWindow ? "Websites saved without text" : "Websites")
            } footer: {
                VStack(alignment: .leading, spacing: PanelMetrics.tight) {
                    if everyWindow { SettingsNote(Self.websitesInVideo) }
                    SettingsNote(Self.scope)
                }
            }
            Section {
                DisclosureGroup(everyWindow ? "Recall’s own list" : "Left out by Recall") {
                    Text(everyWindow ? Self.ownListInVideo : Self.ownList)
                        .foregroundStyle(.quiet)
                    ForEach(ExclusionList.builtInApps, id: \.self) { Text(verbatim: $0) }
                    ForEach(ExclusionList.defaults.hosts, id: \.self) { Text(verbatim: $0) }
                }
            }
        } else {
            Section {
                LabeledContent {
                    Button("Try Again") { model.refresh() }
                } label: {
                    Text("Couldn’t read the list")
                    Text(Self.unreadable(model))
                }
            }
        }
    }

    @ViewBuilder private func rows(_ entries: [ExclusionEntry], empty: String) -> some View {
        if entries.isEmpty { Text(empty).foregroundStyle(.quiet) }
        ForEach(Self.unique(entries), id: \.self) { row($0, among: entries) }
    }

    static func unique(_ entries: [ExclusionEntry]) -> [ExclusionEntry] {
        var seen: Set<ExclusionEntry> = []
        return entries.filter { seen.insert($0).inserted }
    }

    private func row(_ entry: ExclusionEntry, among entries: [ExclusionEntry]) -> some View {
        HStack(spacing: PanelMetrics.gap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.name)
                if let note = entry.note(inUse: model.exclusionsInUse()) {
                    Text(note)
                        .font(.subheadline).foregroundStyle(.quiet)
                }
            }
            .help(entry.text)
            Spacer(minLength: 0)
            Button("Remove") { removing = entry }
                .accessibilityLabel("Remove \(entry.name)")
        }
        .confirmationDialog(
            Self.removalQuestion(entry, everyWindow: everyWindow),
            isPresented: Binding(
                get: { removing == entry },
                set: { if !$0, removing == entry { removing = nil } }
            )
        ) {
            Button(everyWindow && !entry.isApp ? "Save Text Again" : "Record Again") {
                model.handle(.setNeverRecorded(entry, false))
            }
        } message: {
            Text(entry.removalNote(among: entries, everyWindow: everyWindow))
        }
    }

    private func add(_ entries: [ExclusionEntry]) -> some View {
        Menu("Add App…") {
            let apps = running().filter { app in
                let entry = ExclusionEntry.app(app.bundleID)
                return !entry.isCovered(by: .defaults) && !entries.contains { $0.matches(entry) }
            }
            ForEach(apps, id: \.bundleID) { app in
                Button(app.name) {
                    appProblem = nil
                    model.handle(.setNeverRecorded(.app(app.bundleID), true))
                }
            }
            Divider()
            Button("Choose Another App…") {
                appProblem = nil
                choosing = true
            }
        }
        .modifier(ThemeControl())
        .fixedSize()
        .accessibilityIdentifier("recall.settings.never.add")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.application]) { result in
            let choice = Self.choice(FrontApp.choice(result, action: "add"), among: entries)
            appProblem = choice.problem
            if let app = choice.app { model.handle(.setNeverRecorded(.app(app.bundleID), true)) }
        }
    }

    private func addSite() {
        let answer = Self.answer(
            to: site,
            among: model.neverRecorded ?? [],
            everyWindow: everyWindow
        )
        problem = answer.problem
        guard let entry = answer.entry else { return }
        site = ""
        model.handle(.setNeverRecorded(entry, true))
    }

    static func choice(
        _ choice: (app: FrontApp?, problem: String?),
        among entries: [ExclusionEntry]
    ) -> (app: FrontApp?, problem: String?) {
        guard let app = choice.app else { return choice }
        let entry = ExclusionEntry.app(app.bundleID)
        if entry.isCovered(by: .defaults) {
            return (nil, "Recall already leaves out \(app.name).")
        }
        if entries.contains(where: { $0.matches(entry) }) {
            return (nil, "\(app.name) is already in the list.")
        }
        return choice
    }

    static func removalQuestion(_ entry: ExclusionEntry, everyWindow: Bool) -> String {
        everyWindow && !entry.isApp
            ? "Save text from \(entry.name) again?" : "Record \(entry.name) again?"
    }

    static func answer(
        to text: String,
        among entries: [ExclusionEntry],
        everyWindow: Bool = false
    ) -> (entry: ExclusionEntry?, problem: String?) {
        guard let entry = ExclusionEntry.site(typed: text) else {
            return (nil, "That doesn’t look like a website. Type it like example.com.")
        }
        if entry.isCovered(by: .defaults) {
            return (
                nil,
                everyWindow
                    ? "\(entry.text) is already on Recall’s own list."
                    : "Recall already leaves out \(entry.text)."
            )
        }
        if entries.contains(where: { $0.matches(entry) }) {
            return (nil, "\(entry.text) is already in the list.")
        }
        let parent = entry.text.dropFirst("www.".count)
        guard entry.text.hasPrefix("www."), parent.contains(".") else { return (entry, nil) }
        let verb = everyWindow ? "counts only for" : "leaves out only"
        return (entry, "This \(verb) \(entry.text). For all of \(parent), add \(parent).")
    }
}

extension ExclusionEntry {
    var isApp: Bool {
        if case .app = self { true } else { false }
    }

    var text: String {
        switch self {
        case .app(let text), .site(let text): text
        }
    }

    @MainActor var name: String {
        if case .app(let id) = self, isUnderstood { return FrontApp.name(of: id) }
        return text.trimmingCharacters(in: .whitespaces).isEmpty ? "Empty entry" : text
    }

    func removalNote(
        among entries: [ExclusionEntry] = [],
        everyWindow: Bool = false
    ) -> String {
        let what = everyWindow && !isApp ? "its text" : "it"
        if isCovered(by: .defaults) { return "Recall’s own list still leaves \(what) out." }
        var rest = ExclusionList(bundleIDs: [], hosts: [], privateWindowMarkers: [])
        for entry in entries where !entry.matches(self) {
            switch entry {
            case .app(let id): rest.bundleIDs.insert(id)
            case .site(let host): rest.hosts.append(host)
            }
        }
        if isCovered(by: rest) { return "Another entry in your list still leaves \(what) out." }
        if case .app(let id) = self,
            ExclusionList.defaults.exclusionReason(bundleID: id, windowTitle: "", url: nil) != nil
        {
            return "Recall’s own list still leaves out its text and video."
        }
        if everyWindow, !isApp { return "From now on, Recall saves its text too." }
        return "From now on, Recall records it like anything else."
    }

    func note(inUse list: ExclusionList?) -> String? {
        guard isUnderstood else {
            return "Recall doesn’t recognize this entry, so it may not leave anything out."
        }
        guard let list, !isCovered(by: list) else { return nil }
        return
            "Added to config.json while Recall was open. It counts after your next change here, or when you open Recall again."
    }
}

extension ExclusionList {
    static let builtInApps = [
        "1Password", "Authy", "Bitwarden", "Dashlane", "Enpass", "KeePassium", "KeePassXC",
        "Keeper", "Keychain Access", "LastPass", "MacPass", "NordPass", "Passwords",
        "Proton Pass", "RoboForm", "Strongbox",
    ]
}
