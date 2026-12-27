import AppKit
import Foundation
import RecallCore
import RecallKit
import RecallStorage
import SwiftUI
import Testing

@testable import RecallApp

private func bytes(of image: CGImage) throws -> [UInt8] {
    let data = try #require(image.dataProvider?.data as Data?)
    return [UInt8](data)
}

extension GlassLook {
    fileprivate static var sample: GlassLook { WindowTheme.deepWater.look! }
}

private struct EarlierWindow: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid

    func body(content: Content) -> some View {
        content
            .background {
                if solid {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: PanelMetrics.corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PanelMetrics.corner, style: .continuous)
                    .strokeBorder(.primary.opacity(0.16))
                    .allowsHitTesting(false)
            }
    }
}

private final class ActiveWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    @objc(_hasActiveAppearance) func hasActiveAppearance() -> Bool { true }
    @objc(hasKeyAppearance) func hasKeyAppearance() -> Bool { true }
    @objc(hasMainAppearance) func hasMainAppearance() -> Bool { true }
}

private final class SelectedRow: NSView {
    var isStrong = false

    override func draw(_ dirtyRect: NSRect) {
        let gray = NSColor.unemphasizedSelectedContentBackgroundColor
        (isStrong ? NSColor.selectedContentBackgroundColor : gray).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

@MainActor
private func drawSelectedRows(in view: NSView) {
    for part in view.subviews {
        if let effect = part as? NSVisualEffectView, effect.material == .selection {
            guard !effect.isHidden else { continue }
            let row = SelectedRow(frame: effect.frame)
            row.isStrong = effect.isEmphasized
            view.addSubview(row, positioned: .below, relativeTo: effect)
            effect.isHidden = true
        } else {
            drawSelectedRows(in: part)
        }
    }
}

private final class ControlRecord {
    var made = 0
}

private struct ControlSample: View {
    var record = ControlRecord()
    var isEarlier = false
    @State private var isOn = true
    @State private var text = "Synthetic text"
    @State private var amount = 0.4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Synthetic title").font(.headline)
            Text("Synthetic second line")
                .foregroundStyle(isEarlier ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quiet))
            if isEarlier {
                Label("Synthetic gray label", systemImage: "clock").foregroundStyle(.secondary)
                Text("Synthetic gray text").font(.caption).foregroundStyle(.secondary)
                HStack {
                    key
                    Text("Synthetic off").foregroundStyle(.secondary).disabled(true)
                }
                .foregroundStyle(.secondary)
            } else {
                Label("Synthetic gray label", systemImage: "clock").foregroundStyle(.quiet)
                Text("Synthetic gray text").font(.caption).foregroundStyle(.quiet)
                HStack {
                    key
                    Text("Synthetic off").foregroundStyle(.quiet).disabled(true)
                }
                .foregroundStyle(.quiet)
            }
            Text("Synthetic third line")
                .foregroundStyle(isEarlier ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.faint))
            HStack {
                Button("Play Sound") {}.modifier(ThemeProminent())
                Button("Cancel") {}
                Button("Off") {}.disabled(true)
                Button("Delete", role: .destructive) {}
                Button("Show more") {}.modifier(ThemeLink())
            }
            Toggle("Synthetic switch", isOn: $isOn).toggleStyle(.switch)
            HStack {
                Toggle("Synthetic box", isOn: $isOn)
                Menu("Synthetic menu") { Button("One") {} }.modifier(ThemeControl()).fixedSize()
            }
            Picker("Synthetic choice", selection: $isOn) {
                Text("On").tag(true)
                Text("Off").tag(false)
            }
            .modifier(ThemeControl())
            TextField("Synthetic field", text: $text).textFieldStyle(.roundedBorder)
            Slider(value: $amount)
            Label("Synthetic warning", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemeInk(role: .warning))
        }
        .modifier(ThemeWords())
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { record.made += 1 }
    }

    private var key: some View {
        HStack {
            Text("⌘C").foregroundStyle(.primary)
            Text("Copy")
        }
    }
}

@MainActor
private func inMemory<Content: View, Result>(
    _ view: Content,
    _ appearance: NSAppearance.Name = .aqua,
    _ size: NSSize = NSSize(width: 420, height: 420),
    _ use: (NSWindow, NSView) async throws -> Result
) async throws -> Result {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(origin: .zero, size: size)
    let window = ActiveWindow(
        contentRect: host.frame,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.isOpaque = false
    window.backgroundColor = .clear
    window.appearance = NSAppearance(named: appearance)
    window.contentView = host
    defer {
        window.contentView = nil
        window.close()
    }
    for _ in 0..<20 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!window.isVisible)
    return try await use(window, host)
}

@MainActor
private func sharpBitmap(of view: NSView) throws -> NSBitmapImageRep {
    let size = view.bounds.size
    let bitmap = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
    )
    let sharp = try #require(bitmap.retagging(with: .sRGB))
    sharp.size = size
    return sharp
}

private func light(_ bitmap: NSBitmapImageRep, x: Int, y: Int) -> Double {
    var parts = [Int](repeating: 0, count: 5)
    bitmap.getPixel(&parts, atX: x, y: y)
    let part = parts.map { GlassLook.linear(Double($0) / 255) }
    return 0.2126 * part[0] + 0.7152 * part[1] + 0.0722 * part[2]
}

@MainActor
private func settled(
    _ view: some View,
    _ appearance: NSAppearance.Name,
    _ size: NSSize = NSSize(width: 420, height: 420),
    atRest: (NSWindow, NSView) -> Void = { _, _ in }
) async throws -> [UInt8] {
    try await inMemory(view, appearance, size) { window, host in
        var last: [UInt8] = []
        var same = 0
        for _ in 0..<600 where same < 10 {
            host.layoutSubtreeIfNeeded()
            let bitmap = try sharpBitmap(of: host)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let start = try #require(bitmap.bitmapData)
            let count = bitmap.bytesPerRow * bitmap.pixelsHigh
            let now = [UInt8](UnsafeBufferPointer(start: start, count: count))
            same = now == last ? same + 1 : 0
            last = now
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(same == 10, "The window never came to rest")
        atRest(window, host)
        return last
    }
}

private struct Spots {
    static let side = 840
    var count = 0
    var most = 0
    var left = Spots.side
    var top = Spots.side
    var right = -1
    var bottom = -1

    init(_ one: [UInt8], _ other: [UInt8]) {
        guard one.count == other.count else {
            most = 256
            return
        }
        if one == other { return }
        let row = one.count / Self.side
        for y in 0..<Self.side {
            for x in 0..<Self.side {
                let start = y * row + x * 4
                var far = 0
                for part in start..<(start + 4) {
                    far = max(far, abs(Int(one[part]) - Int(other[part])))
                }
                most = max(most, far)
                guard far > 2 else { continue }
                count += 1
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
    }

    var text: String {
        if most > 255 { return "DIFFERENT, the pictures have different sizes" }
        guard count > 0 else { return "same, most \(most)" }
        return "DIFFERENT, \(count) points, most \(most), x \(left)-\(right), y \(top)-\(bottom)"
    }
}

private final class RepeatNotes {
    var lines: [String] = []
}

@MainActor
private func textFields(in view: NSView) -> [NSTextField] {
    view.subviews.flatMap { part -> [NSTextField] in
        if let field = part as? NSTextField { return [field] }
        return textFields(in: part)
    }
}

@MainActor
private func fieldNote(_ window: NSWindow, _ host: NSView) -> String {
    let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
    let fields = textFields(in: host).filter { $0.isEditable }.map { field -> String in
        let place = field.convert(field.bounds, to: host)
        let top = host.isFlipped ? place.minY : host.bounds.height - place.maxY
        return "field x \(Int(place.minX * 2))-\(Int(place.maxX * 2)), "
            + "y \(Int(top * 2))-\(Int((top + place.height) * 2)), "
            + "cursor \(field.currentEditor() != nil)"
    }
    return (fields + ["first responder \(responder)"]).joined(separator: ", ")
}

@MainActor
private func save(_ bytes: [UInt8], to file: URL) throws {
    let bitmap = try #require(
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Spots.side,
            pixelsHigh: Spots.side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: bytes.count / Spots.side,
            bitsPerPixel: 32
        )
    )
    let target = try #require(bitmap.bitmapData)
    for (index, byte) in bytes.enumerated() { target[index] = byte }
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
}

private func difference(_ one: [UInt8], _ other: [UInt8]) -> Int {
    if one == other { return 0 }
    guard one.count == other.count else { return 255 }
    return zip(one, other).map { abs(Int($0) - Int($1)) }.max() ?? 255
}

private func glassColors(in bitmap: NSBitmapImageRep) -> Int {
    let row = Int((8 * CGFloat(bitmap.pixelsHigh) / bitmap.size.height).rounded(.down))
    let edge = bitmap.pixelsWide / 10
    let colors = stride(from: edge, to: bitmap.pixelsWide - edge, by: 2).map { x in
        var parts = [Int](repeating: 0, count: 5)
        bitmap.getPixel(&parts, atX: x, y: row)
        return parts
    }
    return Set(colors).count
}

struct WindowThemeTests {
    @Test(arguments: WindowTheme.allCases.filter { $0.look != nil })
    func everyPointOfAThemeKeepsItsTextReadable(theme: WindowTheme) throws {
        let look = try #require(theme.look)
        let frame = GlassFrame(size: CGSize(width: 720, height: 490), scale: 0.5)
        let part = (0..<256).map { GlassLook.linear(Double($0) / 255) }
        let layered = (0..<256).map { value in
            let plain = Double(value) / 255
            let layer = GlassLook.layer
            return GlassLook.linear(look.isDark ? plain + layer * (1 - plain) : plain * (1 - layer))
        }
        let inks = [look.text, look.smallText, look.accent, look.warning, look.recording]
            .map(GlassLook.luminance)
        let faintest = try #require(look.isDark ? inks.min() : inks.max())
        for moment in 0..<3 {
            let time = GlassFrame.still + Float(moment) * 211
            let image = try #require(GlassPainter.image(look, frame, time: time))
            let pixels = try bytes(of: image)
            for table in [part, layered] {
                var worst = Double.infinity
                for y in 7..<(image.height - 7) {
                    for x in 7..<(image.width - 7) {
                        let index = y * image.bytesPerRow + x * 4
                        let light =
                            0.0722 * table[Int(pixels[index])]
                            + 0.7152 * table[Int(pixels[index + 1])]
                            + 0.2126 * table[Int(pixels[index + 2])]
                        let contrast =
                            look.isDark
                            ? (faintest + 0.05) / (light + 0.05)
                            : (light + 0.05) / (faintest + 0.05)
                        worst = min(worst, contrast)
                    }
                }
                #expect(worst >= 4.5, "\(theme.name) at \(time): \(worst)")
            }
        }
    }

    @Test func clearStaysTheDefaultAndNamesOnDiskStay() {
        #expect(WindowTheme.allCases.first == .clear)
        #expect(WindowTheme.clear.look == nil)
        #expect(WindowTheme(rawValue: "gone") == nil)
        #expect(
            WindowTheme.allCases.map(\.rawValue) == [
                "clear", "prism", "opal", "deepWater", "ember", "sky", "sunrise", "meadow",
                "goldenHour", "dusk", "night",
            ]
        )
    }

    @Test func theDayGoesFromSunriseToNightByTheClock() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        for (month, day) in [(1, 15), (3, 8), (11, 1)] {
            var seen: [Int: WindowTheme] = [:]
            for hour in 0..<24 {
                let parts = DateComponents(
                    year: 2026,
                    month: month,
                    day: day,
                    hour: hour,
                    minute: 30
                )
                let date = try #require(calendar.date(from: parts))
                seen[calendar.component(.hour, from: date)] = WindowTheme.following(
                    date,
                    in: calendar,
                    without: []
                )
                let next = try #require(WindowTheme.nextChange(after: date, in: calendar))
                #expect(next > date && next.timeIntervalSince(date) <= 9 * 3_600)
                let before = next.addingTimeInterval(-1)
                #expect(
                    WindowTheme.following(before, in: calendar, without: [])
                        == WindowTheme.following(date, in: calendar, without: [])
                )
                #expect(
                    WindowTheme.following(next, in: calendar, without: [])
                        != WindowTheme.following(before, in: calendar, without: [])
                )
            }
            for hour in seen.keys {
                let wanted: WindowTheme =
                    switch hour {
                    case 5..<9: .sunrise
                    case 9..<16: .sky
                    case 16..<19: .goldenHour
                    case 19..<21: .dusk
                    default: .night
                    }
                #expect(seen[hour] == wanted, "\(month)/\(day) \(hour)")
            }
        }
    }

    @Test func aThemeThatIsLeftOutIsNeverShown() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let night = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 23))
        )
        let early = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 2))
        )
        for theme in WindowTheme.allCases.dropFirst() {
            #expect(theme.shown(without: [theme]) == .clear)
            #expect(theme.shown(without: []) == theme)
        }
        #expect(WindowTheme.following(night, in: calendar, without: [.night]) == .dusk)
        #expect(WindowTheme.following(early, in: calendar, without: [.night]) == .dusk)
        #expect(WindowTheme.offered.first == .clear)
    }

    @Test func aLargeWindowKeepsItsPictureSmall() {
        for size in [CGSize(width: 720, height: 490), CGSize(width: 3_000, height: 1_800)] {
            let frame = GlassFrame(size: size, scale: 2)
            #expect(Double(frame.width * frame.height * 4) <= GlassFrame.mostBytes * 1.01)
        }
        #expect(GlassFrame(size: CGSize(width: 720, height: 490), scale: 2).scale == 2)
        for size in [CGSize(width: 720, height: 490), CGSize(width: 6_000, height: 3_400)] {
            let places = GlassPainter(GlassLook.sample, size: size).places
            #expect(Double(places) < Double(GlassPainter.mostPlaces) * 1.05)
        }
    }

    @Test func aDrawingNobodyNeedsStops() async {
        let frame = GlassFrame(size: CGSize(width: 720, height: 490), scale: 1)
        let stopped = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await GlassPainter.drawn(GlassLook.sample, frame) == nil
        }
        #expect(await stopped.value)
        #expect(await GlassPainter.drawn(GlassLook.sample, frame) != nil)
    }

    @Test func foundWordsStayReadableInEveryTheme() throws {
        var text = AttributedString("a found word")
        let found = try #require(text.range(of: "found"))
        text[found].backgroundColor = .yellow.opacity(0.32)
        #expect(GlassLook?.none.marking(text) == text)
        for look in WindowTheme.allCases.compactMap(\.look) {
            let marked = GlassLook?.some(look).marking(text)
            #expect(marked[found].foregroundColor != nil)
            #expect(marked[found].backgroundColor != text[found].backgroundColor)
            #expect(marked.runs.filter { $0.foregroundColor != nil }.count == 1)
        }
    }

    @MainActor
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func clearLooksTheSameAsBefore(appearance: NSAppearance.Name) async throws {
        let sample = ControlSample()
        let (before, now) = try await (
            settled(ControlSample(isEarlier: true).modifier(EarlierWindow()), appearance),
            settled(sample.modifier(ThemedWindow(theme: .clear)), appearance)
        )
        #expect(difference(before, now) <= 2)
        let themed = try await settled(sample.modifier(ThemedWindow(theme: .meadow)), appearance)
        #expect(difference(before, themed) > 40)
    }

    @MainActor
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RECALL_CLEAR_REPEAT"] != nil
                && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
        ),
        .timeLimit(.minutes(10))
    )
    func clearRepeatedWithPictures() async throws {
        let folder = URL(
            fileURLWithPath: try #require(
                ProcessInfo.processInfo.environment["RECALL_CLEAR_REPEAT"]
            )
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notes = RepeatNotes()
        let sample = ControlSample()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let look = appearance == .aqua ? "light" : "dark"
            let today = try await settled(
                ControlSample(isEarlier: true).modifier(EarlierWindow()),
                appearance
            ) { notes.lines.append("\(look) today: \(fieldNote($0, $1))") }
            let new = try await settled(
                sample.modifier(ThemedWindow(theme: .clear)),
                appearance
            ) { notes.lines.append("\(look) new: \(fieldNote($0, $1))") }
            _ = try await settled(sample.modifier(ThemedWindow(theme: .meadow)), appearance)
            let todayAgain = try await settled(
                ControlSample(isEarlier: true).modifier(EarlierWindow()),
                appearance
            ) { notes.lines.append("\(look) today-again: \(fieldNote($0, $1))") }
            let newAgain = try await settled(
                sample.modifier(ThemedWindow(theme: .clear)),
                appearance
            ) { notes.lines.append("\(look) new-again: \(fieldNote($0, $1))") }
            let pairs = [
                ("TEST today with new", "test", today, new),
                ("SELF today with today", "self", today, todayAgain),
                ("ALSO new with new", "also", new, newAgain),
            ]
            for (title, short, one, other) in pairs {
                let spots = Spots(one, other)
                notes.lines.append("\(look) \(title): \(spots.text)")
                #expect(spots.most <= 2, "\(look) \(title): \(spots.text)")
                guard spots.most > 2 else { continue }
                try save(one, to: folder.appendingPathComponent("\(look)-\(short)-1.png"))
                try save(other, to: folder.appendingPathComponent("\(look)-\(short)-2.png"))
            }
            try notes.lines.joined(separator: "\n").write(
                to: folder.appendingPathComponent("notes.txt"),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    @MainActor
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func settingsInClearLookTheSameAsBefore(appearance: NSAppearance.Name) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-theme-settings-\(UUID().uuidString)")
        for section in [SettingsSection.recording, .aiApps, .shortcuts, .general, .developer] {
            func page() -> some View {
                let model = SettingsModel(
                    dataDirectory: folder,
                    usage: { nil },
                    handle: { _ in }
                )
                model.section = section
                return SettingsView(model: model, back: {})
            }
            let size = NSSize(width: 720, height: 490)
            let before = try await settled(page().modifier(EarlierWindow()), appearance, size)
            let now = try await settled(
                page().modifier(ThemedWindow(theme: .clear)),
                appearance,
                size
            )
            #expect(difference(before, now) <= 2, "\(section.rawValue)")
        }
    }

    @MainActor
    @Test func newTextNeverSitsOnTheOldGlass() async throws {
        let suite = "recall-theme-swap-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themes = [WindowTheme.opal, .prism, .sky, .night].filter(WindowTheme.offered.contains)
        defaults.set(themes.last?.rawValue, forKey: WindowTheme.key)
        let view = Rectangle().fill(.primary).frame(width: 100, height: 100)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(ThemeWords())
            .modifier(ThemedPanel()).defaultAppStorage(defaults).environment(\.calmGlass, false)
        try await inMemory(view) { _, host in
            for theme in themes {
                var isDrawn = false
                for _ in 0..<1_000 where !isDrawn {
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try sharpBitmap(of: host)
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    isDrawn = glassColors(in: bitmap) > 8
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(isDrawn, "No glass before \(theme.name)")
                defaults.set(theme.rawValue, forKey: WindowTheme.key)
                for _ in 0..<40 {
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try sharpBitmap(of: host)
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let text = light(bitmap, x: 420, y: 380)
                    let glass = light(bitmap, x: 120, y: 120)
                    let contrast = (max(text, glass) + 0.05) / (min(text, glass) + 0.05)
                    #expect(contrast >= 4.5, "\(theme.name)")
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }
    }

    @MainActor
    @Test func pickingAThemeKeepsWhatIsOpen() async throws {
        let suite = "recall-theme-keep-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = ControlRecord()
        let view = ControlSample(record: record).modifier(ThemedPanel()).defaultAppStorage(defaults)
        try await inMemory(view) { window, host in
            for theme in [WindowTheme.prism, .sky, .clear, .night]
            where WindowTheme.offered.contains(theme) {
                defaults.set(theme.rawValue, forKey: WindowTheme.key)
                for _ in 0..<1_000 {
                    host.layoutSubtreeIfNeeded()
                    if window.appearance?.name == theme.appearance?.name { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(window.appearance?.name == theme.appearance?.name, "\(theme.name)")
            }
        }
        #expect(record.made == 1)
    }

    @MainActor
    @Test(arguments: WindowTheme.allCases.filter { $0.look != nil })
    func everyButtonStaysReadableOnItsFill(theme: WindowTheme) async throws {
        let look = try #require(theme.look)
        let names = ["plain", "main", "round", "destructive"]
        let glass = GlassLook.encoded(min(look.limit, 1))
        let view = HStack(spacing: 0) {
            ForEach([true, false], id: \.self) { isEnabled in
                ForEach(names, id: \.self) { name in
                    let button = Button(role: name == "destructive" ? .destructive : nil) {
                    } label: {
                        Rectangle().frame(width: 24, height: 24)
                    }
                    Group {
                        if name == "main" || name == "round" {
                            button.modifier(ThemeProminent(isRound: name == "round"))
                        } else {
                            button
                        }
                    }
                    .disabled(!isEnabled)
                    .frame(width: 60, height: 60)
                }
            }
        }
        .modifier(ThemeWords())
        .environment(\.glass, look)
        .background(Color(.sRGB, red: glass, green: glass, blue: glass))
        try await inMemory(view, .aqua, NSSize(width: 480, height: 60)) { _, host in
            let bitmap = try sharpBitmap(of: host)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            for cell in 0..<(names.count * 2) {
                let text = light(bitmap, x: cell * 120 + 60, y: 60)
                let fill = light(bitmap, x: cell * 120 + 33, y: 60)
                let contrast = (max(text, fill) + 0.05) / (min(text, fill) + 0.05)
                let state = cell < names.count ? "on" : "off"
                #expect(
                    contrast >= 4.5,
                    "\(theme.name) \(names[cell % names.count]) \(state): \(contrast)"
                )
            }
        }
    }

    @MainActor
    @Test(arguments: WindowTheme.allCases.filter { $0.look != nil })
    func missingGlassIsNoticed(theme: WindowTheme) async throws {
        for isMissing in [true, false] {
            let view = Color.clear.modifier(ThemedWindow(theme: theme))
                .environment(\.calmGlass, isMissing)
            try await inMemory(view) { _, host in
                var colors = 0
                for _ in 0..<(isMissing ? 40 : 1_000) where colors <= 8 {
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try sharpBitmap(of: host)
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    colors = glassColors(in: bitmap)
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect((colors > 8) != isMissing, "\(theme.name): \(colors)")
            }
        }
    }

    @Test func whiteStaysReadableOnEveryThemesButton() {
        for look in WindowTheme.allCases.compactMap(\.look) {
            #expect(1.05 / (GlassLook.luminance(look.button) + 0.05) >= 4.5)
            let glass = (min(look.limit, 1) + 0.05)
            for track in TimelineTrack.allCases {
                let ink = GlassLook.luminance(track.ink(isDark: look.isDark)) + 0.05
                #expect(max(ink, glass) / min(ink, glass) >= 3, "\(track)")
            }
            let texts = [look.text, look.smallText, look.accent, look.warning, look.recording]
            for text in texts.map(GlassLook.luminance) {
                let plain = GlassLook.luminance(look.plain)
                #expect((max(text, plain) + 0.05) / (min(text, plain) + 0.05) >= 4.5)
            }
        }
    }

    @MainActor
    @Test func pickingAThemeChangesTheOpenWindow() async throws {
        _ = NSApplication.shared
        let suite = "recall-theme-change-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: Color.clear.modifier(ThemedPanel()).defaultAppStorage(defaults)
        )
        defer {
            window.contentView = nil
            window.close()
        }
        let steps: [(WindowTheme, NSAppearance.Name?)] = [
            (.clear, nil), (.prism, .darkAqua), (.sky, .aqua), (.clear, nil),
        ]
        for (theme, wanted) in steps where WindowTheme.offered.contains(theme) {
            defaults.set(theme.rawValue, forKey: WindowTheme.key)
            for _ in 0..<1_000 {
                window.contentView?.layoutSubtreeIfNeeded()
                if window.appearance?.name == wanted { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(window.appearance?.name == wanted, "\(theme.name)")
        }
        #expect(!window.isVisible)
    }

    @MainActor
    @Test(arguments: [WindowTheme.clear, .prism])
    func closingAThemedWindowLeavesNothing(theme: WindowTheme) async throws {
        _ = NSApplication.shared
        let suite = "recall-theme-close-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(theme.rawValue, forKey: WindowTheme.key)
        weak var kept: NSView?
        func openAndClose() async throws {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(
                rootView: Color.clear.modifier(ThemedPanel()).defaultAppStorage(defaults)
            )
            window.contentView = host
            kept = host
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            window.contentView = nil
            window.close()
        }
        try await openAndClose()
        for _ in 0..<1_000 where kept != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kept == nil)
    }
}

@MainActor
private func photograph(_ window: NSWindow, to file: URL) async throws {
    let screen = try #require(NSScreen.screens.first)
    let place = NSPoint(x: 200, y: 120)
    window.setFrameTopLeftPoint(NSPoint(x: place.x, y: screen.frame.maxY - place.y))
    window.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(600))
    let size = window.frame.size
    let camera = Process()
    camera.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    camera.arguments = [
        "-x", "-R\(Int(place.x)),\(Int(place.y)),\(Int(size.width)),\(Int(size.height))",
        file.path,
    ]
    try camera.run()
    camera.waitUntilExit()
    #expect(camera.terminationStatus == 0)
}

@MainActor
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RECALL_THEME_PICTURES"] != nil),
    .timeLimit(.minutes(30))
)
func themedWindowsDrawInMemory() async throws {
    let folder = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RECALL_THEME_PICTURES"])
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let suite = "recall-theme-pictures-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let isOnScreen =
        ProcessInfo.processInfo.environment["RECALL_THEME_SCREEN"] != nil
        && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
    let isGlass = ProcessInfo.processInfo.environment["RECALL_THEME_GLASS"] != nil
    let workspace = NSWorkspace.shared
    var times = [
        "Reduce Transparency: \(workspace.accessibilityDisplayShouldReduceTransparency)",
        "Increase Contrast: \(workspace.accessibilityDisplayShouldIncreaseContrast)",
    ]

    func draw(
        _ name: String,
        _ theme: WindowTheme,
        _ look: NSAppearance.Name,
        _ view: some View,
        at size: NSSize = NSSize(width: 720, height: 490)
    ) async throws {
        guard !isGlass || isOnScreen || theme == .clear else { return }
        guard !isOnScreen || ["search", "settings", "timeline"].contains(name) else { return }
        defaults.set(theme.rawValue, forKey: WindowTheme.key)
        let host = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height)
                .defaultAppStorage(defaults)
                .environment(\.displayScale, 2)
                .environment(\.calmGlass, theme.look == nil ? nil : false)
                .transformEnvironment(\._accessibilityReduceTransparency) { solid in
                    if isGlass { solid = false }
                }
        )
        host.frame = NSRect(origin: .zero, size: size)
        let window = ActiveWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = theme.appearance ?? NSAppearance(named: look)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        var bitmap = try sharpBitmap(of: host)
        var settled = 0
        var drawn = false
        for _ in 0..<120 where settled < 12 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            if !drawn {
                bitmap = try sharpBitmap(of: host)
                host.cacheDisplay(in: host.bounds, to: bitmap)
                drawn = theme.look == nil || glassColors(in: bitmap) > 8
            }
            if drawn { settled += 1 }
        }
        #expect(drawn, "No glass in \(theme.rawValue) \(name)")
        #expect(!window.isVisible)
        let mode = look == .aqua ? "light" : "dark"
        let file = folder.appendingPathComponent("\(theme.rawValue)-\(name)-\(mode).png")
        if isOnScreen { return try await photograph(window, to: file) }
        drawSelectedRows(in: host)
        bitmap = try sharpBitmap(of: host)
        let took = ContinuousClock().measure {
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
        times.append("\(theme.rawValue) \(name): one picture of the window \(took)")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }

    let fixture = try TimelineFixture()
    defer { fixture.clean() }
    let words = [
        ("Safari", "Synthetic guest house, 120 a night, breakfast included"),
        ("Notes", "Synthetic trip plan: book a room, ask about a late check-in"),
        ("Mail", "Synthetic message: does this week work for everyone?"),
        ("Safari", "Synthetic hotel list, rooms next to the garden"),
    ]
    var items: [SearchItem] = []
    for (index, word) in words.enumerated() {
        items.append(
            try fixture.moment(
                Double(index) * 60,
                updated: Double(index) * 60 + 30,
                app: word.0,
                text: word.1
            )
        )
    }
    items.append(try fixture.speech(75, length: 8, text: "Synthetic speech about a room."))
    let long = try fixture.moment(
        600,
        updated: 630,
        app: "Notes",
        text: (1...40).map { "Synthetic line \($0) about a quiet room next to the garden." }
            .joined(separator: "\n")
    )
    let settings = SettingsModel(
        dataDirectory: fixture.context.dataDirectory,
        usage: { nil },
        handle: { _ in }
    )
    for look in [NSAppearance.Name.aqua, .darkAqua] {
        for theme in WindowTheme.allCases where theme.look == nil || look == .aqua {
            let model = SearchPanelModel()
            model.accept(SearchResponse(items: items, mode: .keyword), for: model.request)
            try await draw(
                "search",
                theme,
                look,
                SearchPanelView(
                    model: model,
                    marks: model.marks,
                    canAccess: { _ in true },
                    dismiss: {}
                )
            )
            try await draw(
                "settings",
                theme,
                look,
                SettingsView(model: settings, back: {})
                    .modifier(ThemedWindow(theme: theme))
            )
            let marked = SearchPanelModel()
            marked.accept(SearchResponse(items: items, mode: .keyword), for: marked.request)
            marked.marks.toggle(at: 1)
            marked.marks.toggle(at: 2)
            marked.selection = 1
            try await draw(
                "marked",
                theme,
                look,
                SearchPanelView(
                    model: marked,
                    marks: marked.marks,
                    canAccess: { _ in true },
                    dismiss: {}
                )
            )
            try await draw(
                "moment",
                theme,
                look,
                MomentDetail(
                    item: long,
                    context: fixture.context,
                    request: SearchRequest(query: "room", limit: 40),
                    canAccess: { true },
                    onBack: {}
                )
                .modifier(ThemedWindow(theme: theme))
            )
            try await draw(
                "small",
                theme,
                look,
                SettingsView(model: settings, back: {})
                    .modifier(ThemedWindow(theme: theme)),
                at: PanelPlaces.least
            )
            try await draw(
                "controls",
                theme,
                look,
                ControlSample().modifier(ThemedWindow(theme: theme))
            )
            settings.section = .theme
            try await draw(
                "themes",
                theme,
                look,
                SettingsView(model: settings, back: {})
                    .environment(\.windowTheme, theme)
                    .modifier(ThemedWindow(theme: theme))
            )
            settings.section = .first
            let player = TimelinePlayerModel()
            try await draw(
                "timeline",
                theme,
                look,
                MomentTimeline(
                    items: items,
                    context: fixture.context,
                    canAccess: { true },
                    onBack: {},
                    player: player
                )
                .modifier(ThemedWindow(theme: theme))
            )
            player.stop()
        }
    }
    let data = fixture.context.dataDirectory
    for app in ["com.apple.TextEdit", "com.example.synthetic"] {
        _ = try ConfigFile.setAppHide(app, duration: .always, dataDirectory: data)
    }
    for entry in [ExclusionEntry.app("com.apple.TextEdit"), .site("synthetic.example")] {
        _ = try ConfigFile.setExclusion(entry, on: true, dataDirectory: data)
    }
    let pages: [(WindowTheme, NSAppearance.Name)] = [
        (.clear, .aqua), (.clear, .darkAqua), (.deepWater, .aqua), (.sunrise, .aqua),
    ]
    for (theme, look) in pages {
        for section in [
            SettingsSection.sound, .neverRecorded, .aiApps, .hiddenApps, .shortcuts, .general,
            .diagnostics, .developer,
        ] {
            settings.section = section
            settings.refresh()
            try await draw(
                "page-\(section)",
                theme,
                look,
                SettingsView(model: settings, back: {})
                    .modifier(ThemedWindow(theme: theme))
            )
        }
    }
    try times.joined(separator: "\n").write(
        to: folder.appendingPathComponent("times.txt"),
        atomically: true,
        encoding: .utf8
    )
}
