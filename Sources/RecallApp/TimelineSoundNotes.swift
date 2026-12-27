import SwiftUI

@MainActor
struct TimelineSoundNotes: View {
    let player: TimelinePlayerModel

    var body: some View {
        if player.playing, player.sound == .on, let status = player.soundPlan?.status,
            !status.isEmpty
        {
            Text(status.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.quiet)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("recall.search.timeline.sound.status")
        }
    }
}
