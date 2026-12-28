import AppKit

let info = Bundle.main.infoDictionary ?? [:]
if let folder = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("/") }) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    DispatchQueue.global().async {
        let text: String
        do { text = "read \(try FileManager.default.contentsOfDirectory(atPath: folder).count) names" } catch { text = "refused \((error as NSError).code)" }
        try? "\(folder): \(text)\n".write(toFile: "/private/tmp/board-look.txt", atomically: true, encoding: .utf8)
        exit(0)
    }
    app.run()
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 160, y: 200, width: 620, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Garden Board"
let label = NSTextField(labelWithString: info["BoardText"] as? String ?? "Garden board")
label.font = .systemFont(ofSize: 24)
label.frame = NSRect(x: 30, y: 140, width: 560, height: 40)
window.contentView?.addSubview(label)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
