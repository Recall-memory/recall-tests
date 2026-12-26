import SwiftUI

struct ThemeGlass: View {
    private struct Wanted: Equatable {
        let look: GlassLook
        let frame: GlassFrame
    }

    let look: GlassLook
    let isCalm: Bool
    @Environment(\.displayScale) private var scale
    @State private var drawn: (look: GlassLook, picture: CGImage)?

    var body: some View {
        GeometryReader { place in
            let wanted = Wanted(look: look, frame: GlassFrame(size: place.size, scale: scale))
            ZStack {
                GlassLook.color(look.plain)
                if !isCalm, let drawn, drawn.look == look {
                    Image(decorative: drawn.picture, scale: 1).resizable()
                }
            }
            .task(id: isCalm ? nil : wanted) {
                guard !isCalm, place.size.width > 0, place.size.height > 0 else {
                    drawn = nil
                    return
                }
                if let shown = drawn {
                    if shown.look == wanted.look {
                        try? await Task.sleep(for: .milliseconds(120))
                    } else {
                        drawn = nil
                    }
                }
                guard !Task.isCancelled else { return }
                let made = await GlassPainter.drawn(wanted.look, wanted.frame)
                if !Task.isCancelled, let made { drawn = (wanted.look, made) }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
