import SwiftUI

struct Page: View {
    @State private var isOn = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("A small window", systemImage: "macwindow").font(.title2).bold()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(0..<4) { row in
                        HStack {
                            Text("Row \(row) with enough words to wrap over more than one line in this window.")
                            Spacer()
                            Button("Allow") {}
                        }
                    }
                    Toggle("A choice", isOn: $isOn)
                    Text("Plain text that explains something, in a rounded box.")
                        .padding(12)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            Button("Start") {}.buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: Page()))
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }
}

@main
enum Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
