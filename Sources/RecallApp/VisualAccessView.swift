import AppKit
import RecallKit
import SwiftUI

struct VisualAccessSection: View {
    @Bindable var model: VisualAccessModel
    var expanded: Set<VisualClientKind> = []

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("Screen images").font(.headline)
                Text("Each app is separate. Text access, set above, doesn’t change here.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(VisualClientKind.allCases.enumerated()), id: \.element) {
                    index,
                    kind in
                    if index > 0 { Divider() }
                    VisualClientRow(
                        model: model,
                        kind: kind,
                        showDetails: expanded.contains(kind)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }
}

private struct VisualClientRow: View {
    @Bindable var model: VisualAccessModel
    let kind: VisualClientKind
    @State var showDetails: Bool

    var body: some View {
        let status = model.status(kind)
        let choice = model.choice(kind)
        let groups = model.groups(for: kind)
        let sole = model.soleCandidate(kind)
        let owner = model.registered[kind]?.fullAccess.flatMap(VisualAccessModel.label)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(kind.displayName).font(.headline)
                Text(choice.label)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel("\(kind.displayName): \(choice.label)")
                Spacer(minLength: 0)
            }
            Text(status.title)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let sole {
                Text(VisualAccessModel.allowDisclosure(kind, launcher: sole.label))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if choice == .automatic, let owner {
                Text(VisualAccessModel.automaticDisclosure(kind, launcher: owner))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions(choice, sole: sole)
            if let turnOff = VisualAccessModel.turnOffNote(choice) {
                Text(turnOff)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let setup = model.setup, setup.kind == kind {
                setupText(setup.text)
            }
            let candidates =
                sole == nil && choice == .ask ? groups.filter { $0.state == .review } : []
            if !candidates.isEmpty {
                Text(VisualAccessModel.allowDisclosure(kind, launcher: "the launcher you choose"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(candidates) { group in
                    candidate(group)
                }
            }
            if let next = status.next {
                Label(next, systemImage: "arrow.right.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let check = model.latestCheck(kind) {
                Label(
                    VisualAccessModel.checkNote(check),
                    systemImage: VisualAccessModel.checkSymbol(check)
                )
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let outcome = model.latestOutcome(kind),
                let note = VisualAccessModel.outcomeNote(outcome.status)
            {
                Label(note, systemImage: "photo")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.hints(kind), id: \.self) { hint in
                Label(hint, systemImage: "info.circle")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.notice, notice.kind == kind {
                Text(notice.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("\(kind.displayName): \(notice.text)")
            }
            if model.registered[kind] != nil || !model.sessions(for: kind).isEmpty {
                DisclosureGroup("Setup and sessions", isExpanded: $showDetails) {
                    details
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder
    private func actions(_ choice: VisualChoice, sole: VisualLauncherGroup?) -> some View {
        HStack(spacing: 8) {
            switch choice {
            case .off:
                Button("Set Up…") { model.showSetup(kind) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Set up screen images for \(kind.displayName)")
            case .unknown:
                Button("Check Again") { model.checkAgain() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Check the \(kind.displayName) image setting again")
            case .ask:
                if let sole {
                    Button("Allow Full Access") { model.allowFullAccess(sole) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel(
                            "Allow full image access for \(kind.displayName) started by \(sole.label)"
                        )
                }
            case .range:
                EmptyView()
            case .automatic:
                Button("Ask Before Sharing") { model.stopFullAccess(kind) }
                    .accessibilityLabel("Ask before sharing images with \(kind.displayName)")
            }
            if choice != .off {
                Button("Turn Off Images") { model.remove(kind) }
                    .accessibilityLabel("Turn off screen images for \(kind.displayName)")
            }
        }
    }

    private func candidate(_ group: VisualLauncherGroup) -> some View {
        HStack {
            Text("Started by \(group.label)").font(.caption)
            Spacer(minLength: 0)
            Button("Allow Full Access") { model.allowFullAccess(group) }
                .accessibilityLabel(
                    "Allow full image access for \(kind.displayName) started by \(group.label)"
                )
        }
        .padding(.leading, 8)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.registered[kind] != nil {
                Button("Show Setup") { model.showSetup(kind) }
                    .accessibilityLabel("Show screen image setup for \(kind.displayName)")
            }
            ForEach(model.sessions(for: kind)) { session in
                sessionRow(session)
            }
        }
        .padding(.top, 4)
    }

    private func setupText(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(VisualAccessModel.setupHeading(kind))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(8)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                .accessibilityLabel("\(kind.displayName) setup")
            HStack {
                Button("Copy \(kind.displayName) Setup") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("Done") { model.closeSetup() }
            }
        }
    }

    private func sessionRow(_ session: VisualSession) -> some View {
        let short = session.id.uuidString.prefix(8)
        let note =
            model.pending.contains(session.id)
            ? "An image request is waiting for your review."
            : VisualAccessModel.sessionNote(model.state(of: session))
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Session \(short) · \(session.hostLabel ?? "unverified launcher")")
                    .font(.caption)
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("End Session") { model.end(session) }
                .accessibilityLabel("End \(kind.displayName) session \(short)")
        }
    }
}
