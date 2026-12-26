import AppKit
import Observation
import RecallCore
import SwiftUI

@MainActor
@Observable
final class QuickSearchShortcut {
    private let configured: HotKeyCombo?
    private let save: (String?) -> Void
    private let register: (HotKeyCombo) throws -> () -> Void
    private let changed: (HotKeyCombo?, String?) -> Void
    private var unregister: (() -> Void)?
    private(set) var active: HotKeyCombo?
    private(set) var issue: String?
    private(set) var listening = false
    private(set) var overridden: Bool

    init(
        configured: HotKeyCombo?,
        saved: String?,
        save: @escaping (String?) -> Void,
        register: @escaping (HotKeyCombo) throws -> () -> Void,
        changed: @escaping (HotKeyCombo?, String?) -> Void
    ) {
        self.configured = configured
        self.save = save
        self.register = register
        self.changed = changed
        overridden = saved != nil
        let restored = saved.flatMap(HotKeyCombo.init(parsing:))
        if let restored, Self.reserved(restored) {
            _ = set(configured)
            issue = "\(restored.symbols) is reserved. Choose another combination."
        } else if let restored {
            if !set(restored), restored != configured {
                let warning = issue
                if set(configured) { issue = warning }
            }
        } else if saved != "" {
            _ = set(configured)
        }
        changed(active, issue)
    }

    func startListening() {
        issue = nil
        listening = true
    }

    func cancel() { listening = false }

    @discardableResult
    func record(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, repeated: Bool = false) -> Bool {
        guard listening else { return false }
        if keyCode == 53 { cancel(); return true }
        guard
            let key = HotKeyCombo(
                keyCode: keyCode,
                control: modifiers.contains(.control),
                option: modifiers.contains(.option),
                command: modifiers.contains(.command),
                shift: modifiers.contains(.shift)
            )
        else {
            issue = "Use a letter, number or Space with Control, Option or Command."
            return !modifiers.contains(.command)
        }
        if Self.reserved(key) {
            issue = "\(key.symbols) is reserved. Choose another combination."
            return false
        }
        if !repeated { choose(key) }
        return true
    }

    private static func reserved(_ key: HotKeyCombo) -> Bool {
        if key.command && key.option && !key.control && !key.shift && key.key == "R" { return true }
        guard key.command, !key.control, !key.option else { return false }
        if key.shift {
            return ["Z", "V", "W", "S", "N", "T", "Q", "3", "4", "5"].contains(key.key)
        }
        return [
            "Q", "W", "C", "X", "V", "A", "Z", "S", "F", "G", "H", "M", "O", "P", "N", "T", "R",
            "SPACE",
        ].contains(key.key)
    }

    func choose(_ key: HotKeyCombo?) {
        if let key, Self.reserved(key) {
            issue = "\(key.symbols) is reserved. Choose another combination."
            return
        }
        listening = false
        guard set(key) else { return }
        overridden = true
        save(key?.text ?? "")
        changed(active, nil)
    }

    func restore() {
        listening = false
        guard set(configured) else { return }
        overridden = false
        save(nil)
        changed(active, nil)
    }

    private func set(_ key: HotKeyCombo?) -> Bool {
        issue = nil
        guard key != active else { return true }
        do {
            let remove = try key.map(register)
            unregister?()
            unregister = remove
            active = key
            return true
        } catch {
            let fallback = active.map { " \($0.symbols) still works." } ?? ""
            issue =
                "\(key?.symbols ?? "That shortcut") is unavailable. Try another combination."
                + fallback
            return false
        }
    }
}

@MainActor
struct QuickSearchShortcutRow: View {
    let shortcut: QuickSearchShortcut

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Quick Search")
                Spacer()
                Button(shortcut.listening ? "Cancel" : shortcut.active?.symbols ?? "Set Shortcut…")
                {
                    if shortcut.listening { shortcut.cancel() } else { shortcut.startListening() }
                }
                .help(
                    shortcut.listening
                        ? "Cancel shortcut entry" : "Press a new Quick Search shortcut"
                )
                .accessibilityLabel(
                    shortcut.listening ? "Cancel shortcut entry" : "Change Quick Search shortcut"
                )
                .accessibilityValue(shortcut.active?.symbols ?? "Off")
                if shortcut.active != nil {
                    Button("Clear") { shortcut.choose(nil) }
                }
                if shortcut.overridden {
                    Button("Reset") { shortcut.restore() }
                        .help("Use the configured Quick Search shortcut")
                }
            }
            if let issue = shortcut.issue {
                Text(issue).foregroundStyle(.quiet)
            }
            if shortcut.listening {
                Text("Press your shortcut now. Esc cancels.")
            } else {
                Text("Choose a letter, number or Space with Control, Option or Command.")
                    .foregroundStyle(.quiet)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear { shortcut.cancel() }
    }
}
