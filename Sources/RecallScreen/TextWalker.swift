import Foundation
import RecallCore

public struct TextWalker {
    public typealias Walk = (text: String, stoppedEarly: Bool)

    public var limits: TextWalkLimits
    var now: () -> ContinuousClock.Instant

    public init(limits: TextWalkLimits = .standard) {
        self.init(limits: limits, now: { ContinuousClock.now })
    }

    init(limits: TextWalkLimits, now: @escaping () -> ContinuousClock.Instant) {
        self.limits = limits
        self.now = now
    }

    public func collectText<Node: AccessibilityNode>(from root: Node) -> String {
        walkText(from: root).text
    }

    public func walkText<Node: AccessibilityNode>(from root: Node) -> Walk {
        walkText(from: root, memory: nil)
    }

    func walkText<Node: AccessibilityNode>(from root: Node, memory: LongWindow?) -> Walk {
        let state = bestWalk(from: root, memory: memory)
        return (finish(state, memory: memory), state.stoppedEarly)
    }

    private func finish(_ state: WalkState, memory: LongWindow?) -> String {
        let text = Self.finishedText(of: state)
        guard let memory else { return text }
        return memory.finish(
            text,
            tookNewest: state.tookNewest,
            couldNotShow: state.couldNotShow,
            at: now()
        )
    }

    private func bestWalk<Node: AccessibilityNode>(
        from root: Node,
        address: String? = nil,
        events: Set<BrowserReadCounts.Event>? = nil,
        memory: LongWindow?
    ) -> WalkState {
        func walk(onlyShown: Bool) -> WalkState {
            var state = WalkState(
                address: address,
                events: events,
                deadline: now() + limits.maxDuration,
                takesOnlyShown: onlyShown
            )
            visit(root, depth: 0, state: &state)
            state.dropMaskedRows(now: now)
            if onlyShown { state.stoppedEarly = true }
            return state
        }
        func isGood(_ state: WalkState) -> Bool {
            state.tookNewest && !state.isFull && (address == nil || state.hasDocumentText)
        }
        var early: WalkState?
        if let memory, memory.isExpected(at: now()) {
            let shown = walk(onlyShown: true)
            if isGood(shown), memory.stillLong(leftOut: shown.leftOut) { return shown }
            early = shown
        }
        var whole = walk(onlyShown: false)
        guard whole.isTooLong, !whole.tookNewest, whole.sawLongList || whole.sawPage else {
            whole.couldNotShow = whole.wasNotTold
            memory?.forget()
            return whole
        }
        guard early != nil || memory?.mayAnswer(at: now()) != false else { return whole }
        let shown = early ?? walk(onlyShown: true)
        guard isGood(shown) else {
            whole.couldNotShow = !whole.isAtTop
            if memory?.hasLastShown == false { memory?.cannotAnswer(at: now()) }
            return whole
        }
        memory?.remember(leftOut: shown.leftOut, at: now())
        return shown
    }

    func browserText<Node: AccessibilityNode>(
        from root: Node,
        address: String,
        verification: BrowserReadCounts? = nil,
        memory: LongWindow? = nil
    ) -> (
        walk: Walk, canReadEmptyDocument: Bool, interfaceOnly: Bool
    ) {
        let state = bestWalk(
            from: root,
            address: address,
            events: verification == nil ? nil : [],
            memory: memory
        )
        let text = finish(state, memory: memory)
        let complete =
            !state.isFull && !state.uncertain && !state.tookNewest && now() < state.deadline
        let empty = !state.hasDocumentText
        if let verification, let events = state.events {
            verification.record(.walk)
            if (state.isFull || (!complete && !state.uncertain)) && !events.contains(.limit) {
                verification.record(.limit)
            }
            if !state.sawWebArea {
                verification.record(.interfaceOnly)
            } else if !empty {
                verification.record(.document)
            } else if complete {
                verification.record(.empty)
            }
            for event in events { verification.record(event) }
        }
        return (
            (text, !complete || !state.sawWebArea || empty),
            complete && state.sawWebArea && empty,
            complete && !state.sawWebArea
        )
    }

    private struct WalkState {
        var address: String?
        var events: Set<BrowserReadCounts.Event>?
        var uncertain = false
        var sawWebArea = false
        var hasDocumentText = false
        let deadline: ContinuousClock.Instant
        var takesOnlyShown = false
        var tookNewest = false
        var isTooLong = false
        var leftOut = 0
        var sawLongList = false
        var sawPage = false
        var couldNotShow = false
        var wasNotTold = false
        var isAtTop = false
        var hidden: [(text: String, isKnown: Bool, first: Int)] = []
        var hiddenReads = 0
        var lines: [String] = []
        var seen: Set<String> = []
        var repeats: [Repeat] = []
        var nodeCount = 0
        var characterCount = 0
        var isFull = false
        var stoppedEarly = false
        var gaps: [Gap] = []
        var end = End.whole

        mutating func markGap() {
            let gap = Gap(line: lines.count, repeats: repeats.count)
            if gaps.last != gap { gaps.append(gap) }
        }

        mutating func runOutOfTime() {
            isFull = true
            stoppedEarly = true
            end = .betweenRows
        }

        mutating func markHidden(_ text: String, isKnown: Bool) {
            guard !text.isEmpty || !isKnown else { return }
            if let last = hidden.last, last.first == lines.count {
                hidden[hidden.count - 1].text = TextWalker.joined([last.text, text])
                hidden[hidden.count - 1].isKnown = last.isKnown && isKnown
            } else {
                hidden.append((text, isKnown, lines.count))
            }
        }

        mutating func dropMaskedRows(now: () -> ContinuousClock.Instant) {
            var above = ""
            var place = 0
            for index in hidden.indices {
                let shown = TextWalker.lastRows(of: lines[place..<hidden[index].first])
                above = TextWalker.joined([above, shown, hidden[index].text])
                hidden[index].text = above
                place = hidden[index].first
            }
            var end = lines.count
            for (text, isKnown, first) in hidden.reversed() {
                guard now() < deadline else { return runOutOfTime() }
                var hidden = text
                if !isKnown, first < end {
                    let row = lines[first].prefix { !TextWalker.isRowBreak($0) }
                    hidden = TextWalker.joined([text, String(row)])
                    let before = lines.count
                    dropRows(1, from: first)
                    end -= before - lines.count
                }
                let rows = TextWalker.rowsMasked(by: hidden, in: Array(lines[first..<end]))
                dropRows(rows, from: first)
                end = first
            }
            hidden = []
        }

        private mutating func dropRows(_ count: Int, from first: Int) {
            for _ in 0..<count where first < lines.count {
                if let end = lines[first].firstIndex(where: TextWalker.isRowBreak) {
                    lines[first].removeSubrange(...end)
                    continue
                }
                lines.remove(at: first)
                gaps = gaps.map {
                    $0.line > first ? Gap(line: $0.line - 1, repeats: $0.repeats) : $0
                }
                repeats = repeats.map {
                    $0.index > first ? Repeat(index: $0.index - 1, text: $0.text ?? "") : $0
                }
            }
        }
    }

    private static func finishedText(of state: WalkState) -> String {
        let (lines, gaps) = restoring(
            state.repeats,
            gaps: state.gaps,
            isCut: state.end != .whole,
            in: state.lines
        )
        return finishedText(lines, gaps: gaps, end: state.end, skipsMarks: state.tookNewest)
    }

    private func visit<Node: AccessibilityNode>(
        _ node: Node,
        depth: Int,
        inDocument: Bool = false,
        inToolbar: Bool = false,
        above: String? = nil,
        shows: ((Node) -> ShownPart)? = nil,
        state: inout WalkState
    ) {
        if state.isFull { return }
        if depth > limits.maxDepth {
            state.events?.insert(.limit)
            state.uncertain = true
            state.stoppedEarly = true
            state.markGap()
            return
        }
        if state.nodeCount >= limits.maxNodes || now() >= state.deadline {
            state.isFull = true
            state.stoppedEarly = true
            state.isTooLong =
                state.nodeCount >= limits.maxNodes || state.sawLongList || state.sawPage
            state.end = .betweenRows
            return
        }
        state.nodeCount += 1

        let (role, isSecure, listed) = node.readNode()
        if isSecure {
            state.events?.insert(.protectedOrFailedRole)
            state.uncertain = true
            if role == nil { state.markGap() }
            return
        }
        let text: String?
        var addressField = false
        if state.address != nil, !inDocument, role == AccessibilityRole.textField {
            if inToolbar {
                addressField = true
                text = node.value
            } else {
                let field = node.readInterfaceField()
                guard let label = field.label, !label.isEmpty, let value = field.value else {
                    state.events?.insert(.field)
                    state.uncertain = true
                    state.markGap()
                    return
                }
                addressField = BrowserURLReader.addressBarLabels.contains(label)
                text = value
            }
        } else {
            let read = visibleText(of: node, role: role)
            text = read?.text
            if read == .failed { state.markGap() }
            if read != nil, text == nil {
                state.uncertain = true
                state.events?.insert(.missingValue)
            }
        }
        if let address = state.address, addressField, text != address {
            let secure = address.hasPrefix("https://") && text == String(address.dropFirst(8))
            let loopback =
                address.hasPrefix("http://127.0.0.1:")
                && URL(string: address)?.host() == "127.0.0.1"
                && text == String(address.dropFirst(7))
            guard secure || loopback else {
                state.events?.insert(.addressConflict)
                state.uncertain = true
                return
            }
        }
        if let text {
            let newest =
                role == AccessibilityRole.textArea && !state.seen.contains(text)
                ? Self.newestText(
                    of: node,
                    reading: text,
                    fitting: limits.maxCharacters - state.characterCount
                ) : .fits
            if newest == .notTold { state.wasNotTold = true }
            if newest == .top, text.count > limits.maxCharacters { state.isAtTop = true }
            if case .kept(let kept, let belowKey) = newest {
                state.markGap()
                state.lines.append(kept)
                state.end = .inRow(belowKey: belowKey)
                state.isFull = true
                state.stoppedEarly = true
                state.tookNewest = true
            } else {
                add(text, above: above, to: &state)
            }
        }
        let shown = text ?? above
        var shows = shows
        if role == AccessibilityRole.webArea {
            state.sawPage = true
            if state.takesOnlyShown, shows == nil, state.address == nil || !state.sawWebArea {
                shows = node.shownPage()
            }
        }
        guard let address = state.address else {
            if listed == nil { state.markGap() }
            visitChildren(listed ?? [], of: node, shows: shows, state: &state) {
                visit($0, depth: depth + 1, above: shown, shows: $1, state: &$2)
            }
            return
        }
        if role == nil || (depth == 0 && role != "AXWindow") {
            state.events?.insert(.missingRole)
            state.uncertain = true
            return
        }
        if inDocument, let text, text.contains(where: { !$0.isWhitespace }) {
            state.hasDocumentText = true
            if role == AccessibilityRole.staticText { state.events?.insert(.staticText) }
        }
        let web = role == AccessibilityRole.webArea
        let children: [Node]?
        if web {
            guard !state.sawWebArea else {
                state.events?.insert(.multipleAreas)
                state.uncertain = true
                return
            }
            state.sawWebArea = true
            let area = node.readWebArea()
            guard !inToolbar, area.url == .value(address) else {
                if area.url == .failed {
                    state.events?.insert(.areaReadFailed)
                    state.markGap()
                } else if area.url == .missing {
                    state.events?.insert(.areaMissingAddress)
                } else {
                    state.events?.insert(.areaConflict)
                }
                state.uncertain = true
                return
            }
            children = area.children
        } else {
            children = listed
        }
        guard let children else {
            state.events?.insert(.childrenFailed)
            state.uncertain = true
            state.markGap()
            return
        }
        visitChildren(children, of: node, shows: shows, state: &state) {
            visit(
                $0,
                depth: depth + 1,
                inDocument: inDocument || web,
                inToolbar: inToolbar || role == AccessibilityRole.toolbar,
                above: shown,
                shows: $1,
                state: &$2
            )
        }
    }

    private static let longList = 50

    private func visitChildren<Node: AccessibilityNode>(
        _ children: [Node],
        of node: Node,
        shows: ((Node) -> ShownPart)?,
        state: inout WalkState,
        visit: (Node, ((Node) -> ShownPart)?, inout WalkState) -> Void
    ) {
        guard let part = shows ?? shownRows(of: node, among: children, state: &state) else {
            for child in children {
                if state.isFull { return }
                visit(child, nil, &state)
            }
            return
        }
        state.tookNewest = true
        var skipped: [Node] = []
        func markSkipped() {
            guard !skipped.isEmpty else { return }
            state.markGap()
            let (text, isKnown) = hiddenText(in: skipped, state: &state)
            state.markHidden(text, isKnown: isKnown)
            skipped = []
        }
        for child in children {
            if state.isFull { return }
            let shown = part(child)
            if shown == .hidden {
                skipped = skipped.suffix(Self.mostHiddenNodes) + [child]
                continue
            }
            markSkipped()
            visit(child, shown == .partly ? shows : nil, &state)
        }
        if !state.isFull { markSkipped() }
    }

    private static let mostHiddenNodes = 40
    private static let mostHiddenReads = 1_500
    private static let farthestLabel = 250

    private func hiddenText<Node: AccessibilityNode>(
        in skipped: [Node],
        state: inout WalkState
    ) -> (text: String, isKnown: Bool) {
        var pieces: [String] = []
        var room = Self.context
        var left = min(Self.mostHiddenNodes, (Self.mostHiddenReads - state.hiddenReads) / 8 + 4)
        var isKnown = true
        func read(_ node: Node, depth: Int) {
            guard room > 0, !state.isFull else { return }
            guard left > 0, depth < limits.maxDepth else {
                if room > Self.context - Self.farthestLabel { isKnown = false }
                return
            }
            guard now() < state.deadline else { return state.runOutOfTime() }
            left -= 1
            state.hiddenReads += 1
            let (role, isSecure, children) = node.readNode()
            if isSecure || children == nil {
                if role == nil || !isSecure { isKnown = false }
                return
            }
            if role == AccessibilityRole.webArea { return }
            for child in (children ?? []).reversed() { read(child, depth: depth + 1) }
            guard room > 0, let own = visibleText(of: node, role: role) else { return }
            if own == .failed { isKnown = false }
            let text = own.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return }
            pieces.append(String(text.suffix(Self.context)))
            room -= text.count
        }
        for node in skipped.reversed() { read(node, depth: 0) }
        return (Self.joined(pieces.reversed()), isKnown)
    }

    static func joined(_ pieces: [String]) -> String {
        String(pieces.filter { !$0.isEmpty }.joined(separator: "\n").suffix(context))
    }

    static func lastRows(of lines: ArraySlice<String>) -> String {
        var room = context
        var kept: [String] = []
        for line in lines.reversed() where room > 0 {
            kept.append(String(line.suffix(context)))
            room -= line.count
        }
        return joined(kept.reversed())
    }

    private func shownRows<Node: AccessibilityNode>(
        of node: Node,
        among children: [Node],
        state: inout WalkState
    ) -> ((Node) -> ShownPart)? {
        guard children.count > Self.longList else { return nil }
        state.sawLongList = true
        guard state.takesOnlyShown, let part = node.shownChildren() else { return nil }
        let shown = children.reduce(0) { $0 + (part($1) == .hidden ? 0 : 1) }
        guard shown > 0, shown < children.count else { return nil }
        state.leftOut += children.count - shown
        return part
    }

    private func visibleText<Node: AccessibilityNode>(
        of node: Node,
        role: String?
    ) -> AttributeRead? {
        switch role {
        case AccessibilityRole.staticText, AccessibilityRole.textField,
            AccessibilityRole.textArea, AccessibilityRole.comboBox:
            node.valueRead
        case AccessibilityRole.heading, AccessibilityRole.link:
            node.titleRead
        case AccessibilityRole.image:
            node.labelRead
        default:
            nil
        }
    }

    private func add(_ rawText: String, above: String?, to state: inout WalkState) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return
        }
        if state.seen.contains(text) {
            if text != above?.trimmingCharacters(in: .whitespacesAndNewlines) {
                state.repeats.append(Repeat(index: state.lines.count, text: text))
            }
            return
        }

        let room = limits.maxCharacters - state.characterCount
        guard Self.isLonger(text, than: room) else {
            state.seen.insert(text)
            state.lines.append(text)
            state.characterCount += text.count
            return
        }
        let (kept, belowKey) = Self.wholeRows(of: text, fitting: room)
        if let kept { state.lines.append(kept) }
        state.end = .inRow(belowKey: belowKey)
        state.isFull = true
        state.stoppedEarly = true
        state.isTooLong = true
    }

    static func isLonger(_ text: String, than count: Int) -> Bool {
        guard count >= 0 else { return true }
        let end = text.index(text.startIndex, offsetBy: count, limitedBy: text.endIndex)
        return end.map { $0 < text.endIndex } ?? false
    }

    static func dropUnfinishedKeyTail(from lines: inout [String]) {
        var rows = lines.joined(separator: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var end = rows.endIndex
        var endLineWasCut = false
        let lastRow = rows.last.map(withoutLineMarkers) ?? ""
        let lastRowIsMarkerOnly =
            lastRow.isEmpty && rows.last?.contains(">") == true
            || listMarkerLength(Substring(lastRow + " ")) != nil
        if lastRow.hasPrefix("-----END") && !lastRow.hasSuffix("-----") {
            end -= 1
            endLineWasCut = true
        } else if lastRowIsMarkerOnly {
            end -= 1
        }
        var start = end
        while start > rows.startIndex, isKeyBodyLine(rows[start - 1]) {
            start -= 1
        }
        let isLongRow = { (row: Substring) in withoutLineMarkers(row).count >= 40 }
        if let firstKeyLine = rows[start..<end].firstIndex(where: isLongRow) {
            end = firstKeyLine
        } else if endLineWasCut && start < end {
            end -= 1
        }
        if end == rows.endIndex {
            return
        }
        rows.removeSubrange(end...)
        let kept = rows.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        lines = kept.isEmpty ? [] : [kept]
    }

    static func isKeyLength(_ line: Substring) -> Bool {
        let row = withoutLineMarkers(line)
        return row.count >= 40 || (row.count >= 20 && SecretChecks.looksRandom(String(row)))
    }

    static func isKeyBodyLine(_ line: Substring) -> Bool {
        let trimmed = withoutLineMarkers(line)
        return !trimmed.isEmpty && trimmed.allSatisfy(isBase64Character)
    }

    static func withoutLineMarkers(_ line: Substring) -> Substring {
        var rest = line
        while let first = rest.first {
            if first.isWhitespace || first == ">" {
                rest = rest.dropFirst()
            } else if let markerLength = listMarkerLength(rest) {
                rest = rest.dropFirst(markerLength)
            } else {
                break
            }
        }
        while rest.last?.isWhitespace == true {
            rest = rest.dropLast()
        }
        return rest
    }

    private static func listMarkerLength(_ line: Substring) -> Int? {
        let marker = line.prefix(while: { $0 != " " })
        guard line.dropFirst(marker.count).first == " " else {
            return nil
        }
        let digits = marker.dropLast()
        let isNumbered =
            marker.last == "." && (1...3).contains(digits.count)
            && digits.allSatisfy { $0.isASCII && $0.isNumber }
        return ["-", "*", "+"].contains(marker) || isNumbered ? marker.count + 1 : nil
    }

    private static func isBase64Character(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "+/=".contains(character))
    }
}
