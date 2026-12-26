import Combine
import Foundation
import RecallKit
import RecallStorage

struct SearchSelectionHandoff: Sendable {
    let items: [SearchItem]
    let context: CaptureContext
    let canAccess: @MainActor () -> Bool
}

struct SearchSelectionActions {
    var viewTimeline: (@MainActor (SearchSelectionHandoff) -> Void)?
    var delete: (@MainActor (SearchSelectionHandoff) -> Void)?
    var copyContext: (@MainActor (SearchSelectionHandoff) -> Void)?
    var reachedRow: @MainActor (Int) -> Void = { _ in }
}

@MainActor
final class SearchSelectionModel: ObservableObject {
    struct Modifiers: OptionSet, Sendable {
        let rawValue: Int
        static let command = Modifiers(rawValue: 1)
        static let shift = Modifiers(rawValue: 2)
    }

    enum Phase: Equatable {
        case idle
        case pressed(row: Int?)
        case ranging(restore: SearchSelection)
    }

    enum Release: Equatable {
        case none
        case open(Int)
    }

    @Published private(set) var selection = SearchSelection() {
        didSet { changes.send() }
    }
    @Published private(set) var phase = Phase.idle {
        didSet {
            if phase != .idle { used() }
            changes.send()
        }
    }
    @Published private(set) var summary = SearchSelection.Summary()
    @Published private(set) var rejected = 0
    @Published private(set) var withdrawn = 0
    @Published private(set) var withdrawnChanged = 0
    @Published private(set) var away = false
    private(set) var rows = SearchRows() {
        didSet { changes.send() }
    }
    let changes = PassthroughSubject<Void, Never>()
    var used: @MainActor () -> Void = {}
    var viewport: CGFloat? {
        didSet { if let viewport, viewport != oldValue, !isPlaced(viewport) { used() } }
    }
    var placed: CGFloat?
    var viewportHeight: CGFloat?
    private(set) var topRequests = 0
    private(set) var barHeld = false
    private var scope: SearchRequest?

    var isDragging: Bool {
        if case .ranging = phase { true } else { false }
    }

    var lead: Int? { selection.lead.flatMap(rows.index(of:)) }

    func isMarked(_ index: Int) -> Bool {
        rows.ids.indices.contains(index) && selection.contains(rows.ids[index])
    }

    func sync(items: [SearchItem], scope request: SearchRequest) {
        var request = request
        request.limit = 0
        rows = SearchRows(items)
        guard request == scope else {
            scope = request
            reset()
            return
        }
        var next = selection
        let dropped = next.reconcile(with: rows)
        if case .ranging(var restore) = phase {
            _ = restore.reconcile(with: rows)
            phase = .ranging(restore: restore)
        }
        if case .pressed(let row?) = phase, !rows.ids.indices.contains(row) { phase = .idle }
        apply(next)
        let counted = selection.summary(in: rows)
        if counted != summary { summary = counted }
        if dropped.missing > 0 || (withdrawn > 0 && dropped.changed > 0) {
            if dropped.changed > 0 { withdrawnChanged += dropped.changed }
            if dropped.missing > 0 { withdrawn += dropped.missing }
        } else if dropped.changed > 0 {
            rejected += dropped.changed
        }
    }

    func startOver() { scope = nil }

    func isPlaced(_ viewport: CGFloat) -> Bool { viewport < 1 || viewport == placed }

    func settle(items: [SearchItem], scope request: SearchRequest) {
        sync(items: items, scope: request)
        guard withdrawn > 0, rejected > 0 else { return }
        withdrawnChanged += rejected
        rejected = 0
    }

    var withdrawnNotice: String? {
        guard withdrawn > 0 else { return nil }
        if withdrawnChanged > 0 {
            let count = withdrawn + withdrawnChanged
            return "\(count) moments changed or are no longer available and were deselected"
        }
        return withdrawn == 1
            ? "1 moment is no longer available and was deselected"
            : "\(withdrawn) moments are no longer available and were deselected"
    }

    func pointerDown(row: Int?, modifiers: Modifiers, cursor: Int? = nil) {
        cancelPointer(restoring: false)
        barHeld = !selection.isEmpty || rejected > 0 || withdrawn > 0
        let restore = selection
        var next = selection
        if modifiers.contains(.command) {
            guard let row, next.begin(.toggle, at: row, in: rows) else { return }
        } else if modifiers.contains(.shift) {
            guard let row, next.begin(.extend, at: row, fallback: cursor, in: rows) else { return }
        } else {
            phase = .pressed(row: row)
            return
        }
        phase = .ranging(restore: restore)
        touch()
        apply(next)
    }

    func pointerMoved(row: Int?, exceeded: Bool) {
        guard let row, rows.ids.indices.contains(row) else { return }
        var next = selection
        switch phase {
        case .idle:
            return
        case .pressed(let origin):
            guard exceeded else { return }
            let restore = selection
            next.begin(.replace, at: origin ?? row, in: rows)
            next.extend(to: row, in: rows)
            touch()
            phase = .ranging(restore: restore)
        case .ranging:
            next.extend(to: row, in: rows)
        }
        apply(next)
    }

    func pointerUp(row: Int?) -> Release {
        guard phase != .idle else { return .none }
        defer { phase = .idle }
        guard case .pressed(let origin) = phase else { return .none }
        guard let origin else {
            clear()
            return .none
        }
        guard origin == row, rows.ids.indices.contains(origin) else { return .none }
        releaseAnchor()
        return .open(origin)
    }

    func cancelPointer(restoring: Bool) {
        if restoring, case .ranging(let restore) = phase { apply(restore) }
        if phase != .idle { phase = .idle }
    }

    func settled() {
        let next = (viewport ?? 0) >= 1
        if next != away { away = next }
    }

    func scrollToTop() {
        viewport = 0
        topRequests += 1
        changes.send()
        settled()
    }

    func cursorMoved() {
        guard phase == .idle else { return }
        releaseAnchor()
    }

    func extend(from cursor: Int, to index: Int) {
        guard phase == .idle else { return }
        var next = selection
        next.begin(.extend, at: index, fallback: cursor, in: rows)
        if rows.ids.indices.contains(index), rows.ids[index] == nil { next.forgetLead() }
        touch()
        apply(next)
    }

    func toggle(at index: Int) {
        guard phase == .idle else { return }
        var next = selection
        next.begin(.toggle, at: index, in: rows)
        touch()
        apply(next)
    }

    func setMarked(_ marked: Bool, at index: Int) {
        guard isMarked(index) != marked else { return }
        toggle(at: index)
    }

    func clear() {
        touch()
        apply(SearchSelection())
    }

    func escape() -> Bool {
        if phase != .idle {
            cancelPointer(restoring: true)
            return true
        }
        guard !selection.isEmpty else { return false }
        clear()
        return true
    }

    func handoff(
        context: CaptureContext,
        canAccess: @escaping @MainActor (CaptureContext) -> Bool
    ) -> SearchSelectionHandoff? {
        guard phase == .idle else { return nil }
        let items = selection.items(in: rows)
        guard !items.isEmpty else { return nil }
        let held = selection.marks
        return SearchSelectionHandoff(items: items, context: context) { [weak self] in
            guard let self, self.selection.marks == held else { return false }
            return canAccess(context)
        }
    }

    private func reset() {
        if phase != .idle { phase = .idle }
        rejected = 0
        forgetWithdrawn()
        viewport = nil
        placed = nil
        settled()
        apply(SearchSelection())
    }

    private func releaseAnchor() {
        var next = selection
        next.release()
        apply(next)
    }

    private func touch() {
        used()
        if rejected != 0 { rejected = 0 }
        forgetWithdrawn()
    }

    private func forgetWithdrawn() {
        if withdrawnChanged != 0 { withdrawnChanged = 0 }
        if withdrawn != 0 { withdrawn = 0 }
    }

    private func apply(_ next: SearchSelection) {
        guard next != selection else { return }
        selection = next
        let counted = next.summary(in: rows)
        if counted != summary { summary = counted }
    }
}
