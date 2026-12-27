import RecallKit
import SwiftUI

@MainActor
struct SearchSelectionBar: View {
    @ObservedObject var marks: SearchSelectionModel
    let actions: SearchSelectionActions
    var notice: String?
    let handoff: @MainActor () -> SearchSelectionHandoff?

    static func isShown(_ marks: SearchSelectionModel, notice: String?) -> Bool {
        guard marks.phase == .idle else { return marks.barHeld }
        return !marks.selection.isEmpty || marks.rejected > 0 || notice != nil
    }

    static func title(_ summary: SearchSelection.Summary) -> String {
        var title = "\(summary.count) selected"
        if summary.gaps > 0 { title += " · \(summary.gaps) \(summary.gaps == 1 ? "gap" : "gaps")" }
        return title
    }

    static func detail(_ summary: SearchSelection.Summary) -> String {
        let moments = summary.count == 1 ? "1 moment selected" : "\(summary.count) moments selected"
        guard summary.gaps > 0 else { return moments }
        let rows = summary.skipped == 1 ? "1 row" : "\(summary.skipped) rows"
        return "\(moments) in \(summary.runs) groups, skipping \(rows) between them"
    }

    static func notice(rejected: Int) -> String? {
        guard rejected > 0 else { return nil }
        return rejected == 1
            ? "1 moment changed and was deselected"
            : "\(rejected) moments changed and were deselected"
    }

    var body: some View {
        HStack(spacing: 10) {
            if !marks.selection.isEmpty {
                Text(Self.title(marks.summary))
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .help(Self.detail(marks.summary))
                    .accessibilityLabel(Self.detail(marks.summary))
                    .accessibilityIdentifier("recall.search.selection.count")
            }
            if let notice = Self.notice(rejected: marks.rejected) ?? notice {
                Text(notice).foregroundStyle(.quiet).lineLimit(1)
                    .accessibilityIdentifier("recall.search.selection.notice")
            }
            Spacer(minLength: 6)
            if !marks.selection.isEmpty {
                Group {
                    if let copyContext = actions.copyContext {
                        Button("Copy Context…") {
                            if let selected = handoff() { copyContext(selected) }
                        }
                        .help("Preview the selected moments as text before copying")
                        .accessibilityIdentifier("recall.search.selection.copy")
                    }
                    if let viewTimeline = actions.viewTimeline {
                        Button("View Timeline") {
                            if let selected = handoff() { viewTimeline(selected) }
                        }
                        .accessibilityIdentifier("recall.search.selection.timeline")
                    }
                    if let delete = actions.delete {
                        Button("Delete…", role: .destructive) {
                            if let selected = handoff() { delete(selected) }
                        }
                        .accessibilityIdentifier("recall.search.selection.delete")
                    }
                }
                .controlSize(.small)
                Button(action: marks.clear) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.quiet)
                }
                .buttonStyle(.plain)
                .help("Clear the selection")
                .accessibilityLabel("Clear selection")
                .accessibilityIdentifier("recall.search.selection.clear")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20)
        .frame(height: 36)
        .background(ThemeFill(plain: 0.08))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recall.search.selection")
    }
}
