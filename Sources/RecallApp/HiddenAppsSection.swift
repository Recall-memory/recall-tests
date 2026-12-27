import AppKit
import RecallCore
import SwiftUI
import UniformTypeIdentifiers

struct HiddenAppsSection: View {
    let model: SettingsModel
    var running: @MainActor () -> [FrontApp] = FrontApp.running
    @State private var choosing = false
    @State private var chosen: FrontApp?
    @State private var problem: String?

    var body: some View {
        let expiry = model.hiddenApps.compactMap(\.until).min()
        Section {
            if model.hiddenAppsUnavailable {
                LabeledContent {
                    Button("Try Again") { model.refresh() }
                } label: {
                    Text("Couldn’t read the hidden apps")
                    Text(NeverRecordedSection.unreadable(model))
                }
            } else {
                if model.hiddenApps.isEmpty {
                    Text("No hidden apps").foregroundStyle(.quiet)
                }
                let names = model.hiddenApps.map { FrontApp.name(of: $0.bundleID) }
                ForEach(Array(zip(model.hiddenApps, names)), id: \.0.bundleID) { rule, name in
                    row(for: rule, name: name, isShared: names.count { $0 == name } > 1)
                }
                add.marked(.hiddenApps, model.mark)
            }
        } footer: {
            SettingsNote(FrontApp.hiddenAppsNote)
        }
        .task(id: expiry) {
            guard let expiry else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                if model.section == .hiddenApps { model.refresh() }
            } catch {}
        }
    }

    @ViewBuilder private var add: some View {
        Menu("Add App…") {
            let hidden = Set(model.hiddenApps.map { $0.bundleID.lowercased() })
            ForEach(running().filter { !hidden.contains($0.bundleID.lowercased()) }, id: \.bundleID)
            { app in
                Menu {
                    choices(for: app)
                } label: {
                    Label {
                        Text(app.name)
                    } icon: {
                        if let icon = app.icon(size: 16) { Image(nsImage: icon) }
                    }
                }
            }
            Divider()
            Button("Choose Another App…") {
                problem = nil
                choosing = true
            }
        }
        .modifier(ThemeControl())
        .fixedSize()
        .accessibilityIdentifier("recall.settings.hidden.add")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.application]) { result in
            (chosen, problem) = FrontApp.choice(result)
        }
        .confirmationDialog(
            "Hide \(chosen?.name ?? "this app") from AI apps?",
            isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
            presenting: chosen
        ) { app in
            ForEach(AppHideDuration.allCases, id: \.menuTitle) { duration in
                Button(duration.menuTitle) { model.handle(.setAppHide(app, duration)) }
            }
        } message: { _ in
            Text(
                "Always hides old and new screens. The others hide screens Recall records from now on and in the last 3 seconds. With a set time, AI apps can often still find a page that is already open."
            )
        }
        if let problem {
            Text(problem).foregroundStyle(.quiet)
        }
    }

    private func choices(for app: FrontApp) -> some View {
        ForEach(AppHideDuration.groups, id: \.title) { group in
            Section(group.title) {
                ForEach(group.choices, id: \.menuTitle) { duration in
                    Button(duration.menuTitle) {
                        problem = nil
                        model.handle(.setAppHide(app, duration))
                    }
                }
            }
        }
    }

    private func row(for rule: ActiveAppHide, name: String, isShared: Bool) -> some View {
        let app = FrontApp(name: name, bundleID: rule.bundleID)
        return HStack(spacing: PanelMetrics.gap) {
            Group {
                if let icon = app.icon(size: 28) {
                    Image(nsImage: icon)
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 22))
                        .foregroundStyle(.quiet)
                }
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: app.name)
                Text(rule.until == nil ? "Old and new screens" : "New screens")
                    .font(.subheadline).foregroundStyle(.quiet)
                if isShared {
                    Text(verbatim: rule.bundleID)
                        .font(.subheadline).foregroundStyle(.quiet)
                }
            }
            .help(rule.bundleID)
            Spacer(minLength: 0)
            Menu(rule.expiryLabel) { choices(for: app) }
                .modifier(ThemeControl())
                .fixedSize()
                .accessibilityLabel("Change duration for \(app.name)")
                .accessibilityValue(rule.expiryLabel)
            Button("Remove") { model.handle(.setAppHide(app, nil)) }
                .accessibilityLabel("Remove screen filter for \(app.name)")
        }
    }
}

extension FrontApp {
    init?(at url: URL) {
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
        self.init(name: FileManager.default.displayName(atPath: url.path), bundleID: bundleID)
    }

    @MainActor static func name(of bundleID: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { FileManager.default.displayName(atPath: $0.path) } ?? bundleID
    }

    static func choice(
        _ result: Result<URL, any Error>,
        own: String? = Bundle.main.bundleIdentifier,
        action: String = "hide"
    ) -> (app: FrontApp?, problem: String?) {
        switch result {
        case .failure:
            return (nil, "Recall couldn’t open that app, so nothing changed.")
        case .success(let url):
            guard let app = FrontApp(at: url) else {
                return (nil, "Recall couldn’t identify that app, so nothing changed.")
            }
            guard app.bundleID.lowercased() != own?.lowercased() else {
                return (nil, "Recall can’t \(action) itself here, so nothing changed.")
            }
            return (app, nil)
        }
    }

    @MainActor static func running() -> [FrontApp] {
        listed(
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
                .map { ($0.localizedName, $0.bundleIdentifier) },
            own: Bundle.main.bundleIdentifier
        )
    }

    static func listed(_ apps: [(name: String?, bundleID: String?)], own: String?) -> [FrontApp] {
        var seen = Set([own?.lowercased()].compactMap { $0 })
        return apps.compactMap { app -> FrontApp? in
            guard let bundleID = app.bundleID, seen.insert(bundleID.lowercased()).inserted
            else { return nil }
            return FrontApp(name: app.name ?? bundleID, bundleID: bundleID)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @MainActor func icon(size: CGFloat) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
            let icon = NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage
        else { return nil }
        icon.size = NSSize(width: size, height: size)
        return icon
    }
}

extension ActiveAppHide {
    var expiryLabel: String {
        guard let until else { return "Always" }
        return "Until \(until.formatted(date: .abbreviated, time: .shortened))"
    }
}
