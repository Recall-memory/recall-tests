import AppKit
import Combine
import RecallKit
import SwiftUI

struct SearchRowLayout: Equatable {
    var rowHeight: CGFloat = 66
    var spacing: CGFloat = 2
    var inset: CGFloat = 10
    var bottom: CGFloat = 8
    var trailer: CGFloat = 0

    var stride: CGFloat { rowHeight + spacing }

    func rowsHeight(_ count: Int) -> CGFloat {
        count == 0 ? 0 : CGFloat(count) * stride - spacing
    }

    func height(_ count: Int) -> CGFloat {
        rowsHeight(count) + trailer + bottom
    }

    func frame(_ index: Int, width: CGFloat) -> CGRect {
        CGRect(
            x: inset,
            y: CGFloat(index) * stride,
            width: max(0, width - inset * 2),
            height: rowHeight
        )
    }

    func row(at y: CGFloat, count: Int) -> Int? {
        guard y >= 0, y < rowsHeight(count) else { return nil }
        return nearestRow(to: y, count: count)
    }

    func nearestRow(to y: CGFloat, count: Int) -> Int? {
        guard count > 0, !y.isNaN else { return nil }
        let bounded = min(max(y, 0), rowsHeight(count))
        return min(count - 1, Int((bounded / stride).rounded(.down)))
    }

    func rows(from top: CGFloat, to bottom: CGFloat, count: Int) -> Range<Int> {
        guard count > 0, bottom > 0, top < rowsHeight(count), top < bottom,
            let first = nearestRow(to: top, count: count),
            let last = nearestRow(to: bottom, count: count)
        else { return 0..<0 }
        return first..<(last + 1)
    }
}

struct AutoscrollRamp: Equatable {
    var zone: CGFloat = 32
    var edgeSpeed: CGFloat = 260
    var gain: CGFloat = 14
    var limit: CGFloat = 4_200

    func velocity(at y: CGFloat, top: CGFloat, bottom: CGFloat) -> CGFloat {
        let zone = min(self.zone, (bottom - top) / 3)
        guard zone > 0, !y.isNaN else { return 0 }
        if y < top + zone { return -speed(top + zone - y, zone: zone) }
        if y > bottom - zone { return speed(y - (bottom - zone), zone: zone) }
        return 0
    }

    private func speed(_ depth: CGFloat, zone: CGFloat) -> CGFloat {
        depth <= zone ? edgeSpeed * depth / zone : min(limit, edgeSpeed + gain * (depth - zone))
    }
}

struct SearchRowCommands {
    var showInTimeline: (@MainActor (Int) -> Void)?
    var copy: (@MainActor (Int) -> Void)?
}

@MainActor
struct SearchResultsList: NSViewRepresentable {
    @ObservedObject var marks: SearchSelectionModel
    let query: String
    let cursor: Int
    let completed: SearchRequest?
    var canInteract: @MainActor () -> Bool = { true }
    let open: @MainActor (Int) -> Void
    var focus: @MainActor (Int) -> Void = { _ in }
    var reachedRow: @MainActor (Int) -> Void = { _ in }
    var pictures: SearchPictures?
    var loadsPictures = true
    var concealed = false
    var commands = SearchRowCommands()
    var trailer: AnyView?
    var trailerHeight: CGFloat = 0

    func makeNSView(context: Context) -> SearchResultsScrollView {
        SearchResultsScrollView(marks: marks)
    }

    func updateNSView(_ view: SearchResultsScrollView, context: Context) {
        view.rows.canInteract = canInteract
        view.rows.open = open
        view.rows.focus = focus
        view.rows.reachedRow = reachedRow
        view.rows.commands = commands
        view.rows.pictures = pictures
        view.rows.loadsPictures = loadsPictures
        view.rows.concealed = concealed
        view.rows.glass = context.environment.glass
        view.rows.update(
            query: query,
            cursor: cursor,
            completed: completed,
            trailer: trailer,
            trailerHeight: trailer == nil ? 0 : trailerHeight
        )
    }
}

@MainActor
final class SearchResultsScrollView: NSScrollView {
    let rows: SearchRowsView

    init(marks: SearchSelectionModel) {
        rows = SearchRowsView(marks: marks)
        super.init(frame: .zero)
        drawsBackground = false
        contentView.drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = rows
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification,
            object: contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard rows.canInteract() else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        guard rows.canInteract() else { return }
        super.scrollWheel(with: event)
    }

    override func tile() {
        super.tile()
        rows.viewportChanged()
    }

    @objc private func scrolled() {
        rows.viewportChanged()
    }
}

@MainActor
final class SearchRowsView: NSView {
    let marks: SearchSelectionModel
    var canInteract: @MainActor () -> Bool = { true }
    private var lastInteractive = true
    var open: @MainActor (Int) -> Void = { _ in }
    var focus: @MainActor (Int) -> Void = { _ in }
    var reachedRow: @MainActor (Int) -> Void = { _ in }
    var commands = SearchRowCommands()
    var pictures: SearchPictures? {
        didSet {
            guard pictures !== oldValue else { return }
            oldValue?.changed = {}
            pictures?.changed = { [weak self] in self?.arrange() }
        }
    }
    var loadsPictures = true
    var concealed = false
    var glass: GlassLook?
    static let grace: TimeInterval = 0.25
    private var shifted: (ids: [SearchEntryID?], rest: CGFloat, jump: CGFloat, at: TimeInterval)?
    private var knownIDs: [SearchEntryID?] = []
    private var excerpts: [Int: (snippet: String, tidy: String)] = [:]
    var ramp = AutoscrollRamp()
    var clock: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private(set) var layout = SearchRowLayout()
    private var query = ""
    private var cursor = 0
    private var completed: SearchRequest?
    private var hosts: [Int: NSHostingView<SearchPanelRow>] = [:]
    private var spare: [NSHostingView<SearchPanelRow>] = []
    private var trailerHost: NSHostingView<AnyView>?
    private var elements: [SearchRowElement] = []
    private var pressPoint: NSPoint?
    private var pressShift = 0
    private var tipped = NSRect.null
    private var tips: [SearchEntryID?] = []
    private var travelled = false
    private var pointer: NSPoint?
    private var autoscroll: Task<Void, Never>?
    private var lastTick: TimeInterval?
    private var lastHold: TimeInterval?
    private var residual: CGFloat = 0
    private var reachedVisible: Int?
    private var reachedDrag: Int?
    private var primed = false
    private var restored = false
    private var viewportHeight: CGFloat = 0
    private var revealing = true
    private var settling: Task<Void, Never>?
    private var watching: AnyCancellable?
    private var topRequests: Int

    init(marks: SearchSelectionModel) {
        self.marks = marks
        topRequests = marks.topRequests
        super.init(frame: .zero)
        watching = marks.changes.sink { [weak self] in self?.modelChanged() }
        modelChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    var isAutoscrolling: Bool { autoscroll != nil }
    var isSettling: Bool { settling != nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard canInteract(), let superview, !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let trailerHost, trailerHost.frame.contains(local) { return super.hitTest(point) }
        return self
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        endGesture()
        if marks.phase != .idle {
            Task { [marks] in marks.cancelPointer(restoring: false) }
        }
        guard let window else { return }
        center.addObserver(
            self,
            selector: #selector(interrupt),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(interrupt),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    func update(
        query: String,
        cursor: Int,
        completed: SearchRequest?,
        trailer: AnyView? = nil,
        trailerHeight: CGFloat = 0
    ) {
        let interactive = canInteract()
        if interactive != lastInteractive {
            lastInteractive = interactive
            if !interactive { endGesture() }
            if let window { NSAccessibility.post(element: window, notification: .layoutChanged) }
        }
        var completed = completed
        completed?.limit = 0
        let moved = cursor != self.cursor
        let replaced = completed != self.completed
        self.query = query
        self.cursor = cursor
        self.completed = completed
        place(
            trailer.map { AnyView($0.modifier(ThemeText(look: glass))) },
            height: trailerHeight
        )
        trailerHost?.isHidden = !interactive
        arrange()
        if replaced { reachedVisible = nil }
        if replaced, primed {
            revealing = cursor > 0
            returnToTop()
        } else if moved || !primed {
            revealing = true
        }
        primed = true
        revealCursor()
        settleSoon()
    }

    func viewportChanged() {
        arrange()
        revealCursor()
        if !revealing, let clip = enclosingScrollView?.contentView, clip.bounds.height > 0 {
            if clip.bounds.height < viewportHeight, let lead = marks.lead { reveal(lead) }
            viewportHeight = clip.bounds.height
            marks.viewport = clip.bounds.minY
            marks.viewportHeight = clip.bounds.height
        }
        settleSoon()
    }

    func tick() {
        guard canInteract(), isAutoscrolling, marks.isDragging, let pointer,
            let clip = enclosingScrollView?.contentView
        else { return }
        let now = clock()
        let elapsed = min(0.1, max(0, now - (lastTick ?? now)))
        lastTick = now
        let visible = clip.bounds
        let velocity = ramp.velocity(
            at: clip.convert(pointer, from: nil).y,
            top: visible.minY,
            bottom: visible.maxY
        )
        if velocity == 0 {
            residual = 0
        } else {
            let scale = window?.backingScaleFactor ?? 1
            let wanted = velocity * elapsed + residual
            let step = (wanted * scale).rounded(.towardZero) / scale
            let limit = max(0, frame.height - visible.height)
            let target = min(limit, max(0, visible.minY + step))
            residual = target == visible.minY + step ? wanted - step : 0
            scroll(to: target)
            settle()
        }
        let last = marks.rows.count - 1
        guard last >= 0, reachedDrag == last else { return }
        if let lastHold, now - lastHold < 0.25 { return }
        lastHold = now
        reachedRow(last)
    }

    override func mouseDown(with event: NSEvent) {
        (window as? SearchWindow)?.leaveQuery()
        guard canInteract() else { return }
        let point = convert(event.locationInWindow, from: nil)
        let aimed = aimedRow(at: point.y)
        guard aimed != .gone else { return }
        var modifiers: SearchSelectionModel.Modifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        marks.pointerDown(
            row: aimed.index,
            modifiers: modifiers,
            cursor: cursor
        )
        guard marks.phase != .idle else { return }
        pressShift =
            aimed.index.flatMap { index in
                layout.row(at: point.y, count: marks.rows.count).map { index - $0 }
            } ?? 0
        pressPoint = event.locationInWindow
        pointer = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard canInteract() else { interrupt(); return }
        guard marks.phase != .idle else { return }
        let location = event.locationInWindow
        pointer = location
        let travel = pressPoint.map { hypot($0.x - location.x, $0.y - location.y) }
        if travel.map({ $0 > 4 }) ?? true { travelled = true }
        guard travelled else { return }
        dragMoved(exceeded: true)
        if marks.isDragging { startAutoscroll() }
    }

    override func mouseUp(with event: NSEvent) {
        guard canInteract() else { interrupt(); return }
        let point = convert(event.locationInWindow, from: nil)
        let row =
            visibleRect.contains(point)
            ? layout.row(at: point.y, count: marks.rows.count).map {
                travelled ? $0 : $0 + pressShift
            } : nil
        let ranged = marks.isDragging
        let release = marks.pointerUp(row: row)
        endGesture()
        if case .open(let index) = release {
            open(index)
        } else if ranged, let lead = marks.lead {
            focus(lead)
        }
    }

    @objc private func interrupt() {
        marks.cancelPointer(restoring: false)
        endGesture()
    }

    private var visibleRows: Range<Int> {
        let visible = visibleRect
        return layout.rows(from: visible.minY, to: visible.maxY, count: marks.rows.count)
    }

    enum Aim: Equatable {
        case row(Int)
        case none
        case gone

        var index: Int? { if case .row(let index) = self { index } else { nil } }
    }

    private func noteShift() {
        let ids = marks.rows.ids
        guard ids != knownIDs else { return }
        let top = enclosingScrollView?.contentView.bounds.minY ?? 0
        shifted = knownIDs.isEmpty || concealed ? nil : (knownIDs, top, 0, clock())
        knownIDs = ids
        excerpts = [:]
    }

    @objc func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData: UnsafeMutableRawPointer?
    ) -> String {
        guard canInteract(), let index = layout.row(at: point.y, count: marks.rows.count) else {
            return ""
        }
        return resultRow(at: index).tip
    }

    func aimedRow(at y: CGFloat) -> Aim {
        let count = marks.rows.count
        let top = enclosingScrollView?.contentView.bounds.minY ?? 0
        guard let shifted, clock() - shifted.at < Self.grace, shifted.rest == top else {
            return layout.row(at: y, count: count).map(Aim.row) ?? .none
        }
        guard let before = layout.row(at: y + shifted.jump, count: shifted.ids.count) else {
            return layout.row(at: y, count: count).map(Aim.row) ?? .none
        }
        guard let id = shifted.ids[before] else { return .gone }
        return marks.rows.index(of: id).map(Aim.row) ?? .gone
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard canInteract() else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        guard case .row(let index) = aimedRow(at: point.y),
            marks.rows.ids.indices.contains(index)
        else { return nil }
        focus(index)
        return menu(forRow: index)
    }

    func menu(forRow index: Int) -> NSMenu {
        let id = marks.rows.ids[index]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(
            _ title: String,
            _ symbol: String,
            key: String = "",
            modifiers: NSEvent.ModifierFlags = .command,
            _ action: @escaping @MainActor (Int) -> Void
        ) {
            let item = SearchRowMenuItem(title: title) { [weak self] in
                guard let self, self.canInteract(), let id, let row = self.marks.rows.index(of: id)
                else { return }
                action(row)
            }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
            menu.addItem(item)
        }
        add("Open", "arrow.up.forward.app", key: "\r", modifiers: []) { [weak self] in
            self?.open($0)
        }
        if let show = commands.showInTimeline {
            add("Show in Timeline", "timeline.selection", key: "r") { show($0) }
        }
        if let copy = commands.copy {
            add("Copy Text", "doc.on.doc", key: "c") { copy($0) }
        }
        menu.addItem(.separator())
        let marked = marks.isMarked(index)
        add(
            marked ? "Deselect" : "Select",
            marked ? "circle" : "checkmark.circle",
            key: "\r"
        ) { [weak self] in self?.marks.toggle(at: $0) }
        return menu
    }

    private func modelChanged() {
        noteShift()
        let count = marks.rows.count
        if elements.count != count {
            reachedVisible = nil
            reachedDrag = nil
            settleSoon()
        }
        matchElements()
        if marks.phase == .idle { endGesture() } else if !marks.isDragging { stopAutoscroll() }
        arrange()
        if topRequests != marks.topRequests {
            topRequests = marks.topRequests
            revealing = false
            returnToTop()
        }
    }

    private func matchElements() {
        let entries = marks.rows.ids.indices.map(entry)
        guard elements.map(\.entry) != entries else { return }
        var known: [SearchRowElement.Entry: SearchRowElement] = [:]
        for element in elements where element.entry.id != nil { known[element.entry] = element }
        elements = entries.enumerated().map { index, entry in
            guard let element = known.removeValue(forKey: entry) else {
                return SearchRowElement(entry: entry, index: index, list: self)
            }
            element.index = index
            return element
        }
    }

    private func entry(at index: Int) -> SearchRowElement.Entry {
        SearchRowElement.Entry(id: marks.rows.ids[index], time: marks.rows.items[index].time)
    }

    fileprivate func holds(_ element: ObjectIdentifier, at index: Int) -> Bool {
        canInteract() && elements.indices.contains(index)
            && ObjectIdentifier(elements[index]) == element
            && marks.rows.ids.indices.contains(index)
            && entry(at: index) == elements[index].entry
    }

    private func index(of element: SearchRowElement) -> Int? {
        holds(ObjectIdentifier(element), at: element.index) ? element.index : nil
    }

    private func returnToTop() {
        if let rest = shifted?.rest {
            shifted?.jump += rest
            shifted?.rest = 0
        }
        scroll(to: 0)
    }

    private func settle() {
        marks.settled()
        if marks.isDragging, travelled { dragMoved(exceeded: true) }
        guard let last = visibleRows.last, last != reachedVisible else { return }
        reachedVisible = last
        reachedRow(last)
    }

    private func settleSoon() {
        guard settling == nil else { return }
        settling = Task { [weak self] in
            guard let self else { return }
            self.settling = nil
            self.settle()
        }
    }

    private func arrange() {
        let rows = marks.rows
        if let clip = enclosingScrollView?.contentView {
            let size = NSSize(
                width: clip.bounds.width,
                height: max(layout.height(rows.count), clip.bounds.height)
            )
            if frame.size != size {
                let lowest = max(0, size.height - clip.bounds.height)
                if clip.bounds.minY > lowest, marks.isPlaced(clip.bounds.minY) {
                    marks.placed = lowest
                }
                setFrameSize(size)
            }
        }
        trailerHost?.frame = NSRect(
            x: 0,
            y: layout.rowsHeight(rows.count),
            width: bounds.width,
            height: layout.trailer
        )
        let visible = visibleRect
        let wanted = layout.rows(
            from: visible.minY - layout.stride,
            to: visible.maxY + layout.stride,
            count: rows.count
        )
        pictures?.show(wanted.map { rows.items[$0] })
        for (index, host) in hosts where !wanted.contains(index) {
            host.isHidden = true
            spare.append(host)
            hosts[index] = nil
        }
        for index in wanted {
            let row = resultRow(at: index)
            let host = hosts[index] ?? spare.popLast() ?? makeHost(row)
            host.rootView = row
            host.frame = layout.frame(index, width: bounds.width)
            host.isHidden = false
            hosts[index] = host
        }
        let onScreen = visibleRows
        if tipped != visible || tips != rows.ids {
            tipped = visible
            tips = rows.ids
            removeAllToolTips()
            for index in onScreen {
                addToolTip(layout.frame(index, width: bounds.width), owner: self, userData: nil)
            }
        }
        if loadsPictures, canInteract(), !onScreen.isEmpty {
            pictures?.want(onScreen.map { rows.items[$0] })
        }
    }

    private func excerpt(at index: Int) -> String {
        let item = marks.rows.items[index]
        if let known = excerpts[index], known.snippet == item.snippet { return known.tidy }
        let tidy = SearchPanelRow.tidy(item)
        excerpts[index] = (item.snippet, tidy)
        return tidy
    }

    private func resultRow(at index: Int) -> SearchPanelRow {
        SearchPanelRow(
            item: marks.rows.items[index],
            query: completed?.query ?? query,
            selected: cursor == index,
            marked: marks.selection.contains(marks.rows.ids[index]),
            phrase: completed?.phrase == true,
            picture: pictures?.image(for: marks.rows.items[index]),
            tidied: excerpt(at: index),
            glass: glass
        )
    }

    private func makeHost(_ row: SearchPanelRow) -> NSHostingView<SearchPanelRow> {
        let host = NSHostingView(rootView: row)
        host.sizingOptions = []
        host.safeAreaRegions = []
        addSubview(host)
        return host
    }

    private func place(_ trailer: AnyView?, height: CGFloat) {
        layout.trailer = trailer == nil ? 0 : height
        guard let trailer else {
            trailerHost?.removeFromSuperview()
            trailerHost = nil
            return
        }
        if let trailerHost {
            trailerHost.rootView = trailer
        } else {
            let host = NSHostingView(rootView: trailer)
            host.sizingOptions = []
            addSubview(host)
            trailerHost = host
        }
    }

    private func scroll(to y: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let target = min(max(0, frame.height - clip.bounds.height), max(0, y))
        if marks.isPlaced(clip.bounds.minY) { marks.placed = target }
        if let rest = shifted?.rest, rest == clip.bounds.minY {
            shifted?.jump += rest - target
            shifted?.rest = target
        }
        guard target != clip.bounds.minY else { return }
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: target))
        scroll.reflectScrolledClipView(clip)
    }

    private func revealCursor() {
        guard revealing, let clip = enclosingScrollView?.contentView, clip.bounds.height > 0,
            !marks.rows.ids.isEmpty
        else { return }
        revealing = false
        if !restored, let viewport = marks.viewport {
            restored = true
            let placed = marks.placed
            scroll(to: viewport)
            marks.placed = placed
            return
        }
        restored = true
        reveal(cursor)
    }

    private func reveal(_ index: Int) {
        guard marks.rows.ids.indices.contains(index),
            let clip = enclosingScrollView?.contentView
        else { return }
        let row = layout.frame(index, width: bounds.width)
        if row.minY < clip.bounds.minY {
            scroll(to: row.minY)
        } else if row.maxY > clip.bounds.maxY {
            scroll(to: row.maxY - clip.bounds.height)
        }
    }

    private func dragMoved(exceeded: Bool) {
        guard let pointer else { return }
        let visible = visibleRect
        let y = min(max(convert(pointer, from: nil).y, visible.minY), visible.maxY - 1)
        let row = layout.nearestRow(to: y, count: marks.rows.count)
        marks.pointerMoved(row: row, exceeded: exceeded)
        guard marks.isDragging, let row, row != reachedDrag else { return }
        reachedDrag = row
        reachedRow(row)
    }

    private func startAutoscroll() {
        guard autoscroll == nil else { return }
        lastTick = clock()
        lastHold = nil
        residual = 0
        autoscroll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self, self.isAutoscrolling else { return }
                self.tick()
            }
        }
    }

    private func stopAutoscroll() {
        autoscroll?.cancel()
        autoscroll = nil
        lastTick = nil
        lastHold = nil
        residual = 0
    }

    private func endGesture() {
        stopAutoscroll()
        pressPoint = nil
        pressShift = 0
        travelled = false
        pointer = nil
        reachedDrag = nil
    }

    fileprivate func label(_ index: Int) -> String? {
        let items = marks.rows.items
        guard items.indices.contains(index) else { return nil }
        return resultRow(at: index).summary
    }

    fileprivate func isSelected(_ index: Int) -> Bool {
        guard marks.rows.ids.indices.contains(index) else { return false }
        return marks.selection.isEmpty ? cursor == index : marks.isMarked(index)
    }

    fileprivate func screenFrame(_ index: Int) -> NSRect {
        guard let window, marks.rows.ids.indices.contains(index) else { return .zero }
        let frame = convert(layout.frame(index, width: bounds.width), to: nil)
        return window.convertToScreen(frame)
    }

    fileprivate func press(_ index: Int) -> Bool {
        guard marks.rows.ids.indices.contains(index) else { return false }
        open(index)
        return true
    }

    fileprivate func perform(_ command: (@MainActor (Int) -> Void)?, _ index: Int) -> Bool {
        guard canInteract(), let command, marks.rows.ids.indices.contains(index) else {
            return false
        }
        command(index)
        return true
    }

    fileprivate func extend(to index: Int) -> Bool {
        guard canInteract(), marks.rows.ids.indices.contains(index) else { return false }
        marks.extend(from: cursor, to: index)
        return true
    }

    override func isAccessibilityElement() -> Bool { canInteract() }

    override func accessibilityRole() -> NSAccessibility.Role? { .list }

    override func accessibilityLabel() -> String? { "Search results" }

    override func accessibilityIdentifier() -> String { "recall.search.results" }

    override func accessibilityOrientation() -> NSAccessibilityOrientation { .vertical }

    override func accessibilityChildren() -> [Any]? {
        guard canInteract() else { return [] }
        var children: [Any] = elements
        if let trailerHost { children.append(trailerHost) }
        return children
    }

    override func accessibilityVisibleChildren() -> [Any]? {
        guard canInteract() else { return [] }
        var children: [Any] = visibleRows.compactMap {
            elements.indices.contains($0) ? elements[$0] : nil
        }
        if let trailerHost, trailerHost.frame.intersects(visibleRect) {
            children.append(trailerHost)
        }
        return children
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        guard canInteract() else { return [] }
        return elements.filter { isSelected($0.index) }
    }

    override func setAccessibilitySelectedChildren(_ children: [Any]?) {
        guard canInteract() else { return }
        let wanted = Set(
            (children ?? []).compactMap { ($0 as? SearchRowElement).flatMap(index(of:)) }
        )
        for index in marks.rows.ids.indices { marks.setMarked(wanted.contains(index), at: index) }
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard MainActor.assumeIsolated({ canInteract() }) else { return nil }
        if let row = MainActor.assumeIsolated({ element(atScreen: point) }) { return row }
        if let trailer = MainActor.assumeIsolated({ trailer(atScreen: point) }) { return trailer }
        return self
    }

    private func trailer(atScreen point: NSPoint) -> NSHostingView<AnyView>? {
        guard let window, let trailerHost else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        return trailerHost.frame.contains(local) ? trailerHost : nil
    }

    private func element(atScreen point: NSPoint) -> SearchRowElement? {
        guard let window else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard let index = layout.row(at: local.y, count: marks.rows.count),
            elements.indices.contains(index)
        else { return nil }
        return elements[index]
    }
}

final class SearchRowMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func chosen() {
        let run = run
        MainActor.assumeIsolated { run() }
    }
}

final class SearchRowElement: NSAccessibilityElement, @unchecked Sendable {
    struct Entry: Hashable {
        let id: SearchEntryID?
        let time: Date
    }

    let entry: Entry
    fileprivate(set) var index: Int
    private weak var list: SearchRowsView?

    init(entry: Entry, index: Int, list: SearchRowsView) {
        self.entry = entry
        self.index = index
        self.list = list
        super.init()
    }

    private func onRow<Value: Sendable>(
        _ body: @MainActor (SearchRowsView, Int) -> Value
    ) -> Value? {
        MainActor.assumeIsolated { [list, index, element = ObjectIdentifier(self)] in
            guard let list, list.holds(element, at: index) else { return nil }
            return body(list, index)
        }
    }

    override func isAccessibilityElement() -> Bool { onRow { _, _ in true } ?? false }

    override func accessibilityParent() -> Any? {
        let parent: SearchRowsView? = onRow { list, _ in list }
        return parent
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func accessibilityIdentifier() -> String { "recall.search.row.\(index)" }

    override func accessibilityLabel() -> String? { onRow { $0.label($1) } ?? nil }

    override func accessibilityFrame() -> NSRect { onRow { $0.screenFrame($1) } ?? .zero }

    override func isAccessibilitySelected() -> Bool { onRow { $0.isSelected($1) } ?? false }

    override func setAccessibilitySelected(_ selected: Bool) {
        _ = onRow { $0.marks.setMarked(selected, at: $1) }
    }

    override func accessibilityPerformPress() -> Bool { onRow { $0.press($1) } ?? false }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let marked = onRow({ $0.marks.isMarked($1) }) else { return nil }
        func action(
            _ name: String,
            _ body: @escaping @MainActor (SearchRowsView, Int) -> Bool
        ) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) { [weak self] in self?.onRow(body) ?? false }
        }
        return [
            action(marked ? "Remove from selection" : "Add to selection") { list, row in
                list.marks.setMarked(!marked, at: row)
                return true
            },
            action("Select through here") { $0.extend(to: $1) },
            action("Show in Timeline") { $0.perform($0.commands.showInTimeline, $1) },
            action("Copy text") { $0.perform($0.commands.copy, $1) },
        ]
    }
}
