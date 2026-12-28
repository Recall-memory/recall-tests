import RecallKit
import RecallStorage
import SwiftUI

@MainActor
struct MomentTimeline: View {
    @Environment(\.glass) private var glass
    let items: [RecallKit.SearchItem]
    let context: CaptureContext
    let canAccess: @MainActor () -> Bool
    let onBack: () -> Void
    var offloaded: OffloadedMedia?
    let player: TimelinePlayerModel

    @FocusState private var backFocused: Bool
    @FocusState private var expandFocused: Bool
    @AccessibilityFocusState private var readingBack: Bool

    var body: some View {
        VStack(spacing: 0) {
            header.modifier(ThemeWords())
            Divider()
            if player.loading {
                ProgressView("Opening timeline…")
                    .modifier(ThemeWords())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = player.notice {
                Label(message, systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.quiet)
                    .modifier(ThemeWords())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.canShow, let evidence = player.evidence {
                let staged = player.recent != nil || !evidence.selection.stretches.isEmpty
                HStack(alignment: .top, spacing: 14) {
                    if staged { stage }
                    transcript(evidence)
                        .frame(maxWidth: staged ? player.expanded ? 340 : 250 : .infinity)
                }
                .modifier(ThemeWords())
                .padding(.horizontal, PanelMetrics.edge)
                .padding(.vertical, 14)
                .frame(maxHeight: .infinity)
                if let recent = player.recent {
                    Divider()
                    recentControls(evidence, recent: recent).layoutPriority(1)
                } else if staged {
                    Divider()
                    controls(evidence).layoutPriority(1)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .tint(glass.control)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .soundConfirmation(
            request: player.pendingSound,
            identifier: "recall.search.timeline.sound",
            answer: player.answerSound
        )
        .onChange(of: player.sound) { old, new in
            if old == .asking, new == .muted, !player.hasSpeech {
                backFocused = true
                readingBack = true
            }
        }
        .background(TimelineWindowSize(expanded: player.expanded))
        .task(id: ObjectIdentifier(player)) {
            await player.load(
                items: items,
                context: context,
                offloaded: offloaded,
                canAccess: canAccess
            )
        }
        .onDisappear { player.stop() }
    }

    private var subtitle: String? {
        guard player.canShow, let evidence = player.evidence else { return nil }
        if let recent = player.recent, let window = player.window {
            let from = window.start.formatted(date: .omitted, time: .standard)
            let to = window.end.formatted(date: .omitted, time: .standard)
            let shown = evidence.lines.count
            let count = shown == 1 ? "1 moment" : "\(shown) moments"
            return "\(RecentReplay.title(recent.seconds)) · \(from) to \(to) · \(count)"
        }
        let shown = evidence.lines.count
        var parts = [shown == 1 ? "1 moment" : "\(shown) moments"]
        if let first = evidence.selection.stretches.first,
            let last = evidence.selection.stretches.last
        {
            let day = first.start.formatted(.dateTime.month(.abbreviated).day())
            let from = first.start.formatted(date: .omitted, time: .standard)
            let to = last.end.formatted(date: .omitted, time: .standard)
            parts.append(first.start == last.end ? "\(day), \(from)" : "\(day), \(from) to \(to)")
        }
        if !evidence.unavailable.isEmpty { parts.append("\(evidence.unavailable.count) not shown") }
        return parts.joined(separator: " · ")
    }

    private var header: some View {
        HStack(spacing: PanelMetrics.tight) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .buttonStyle(
                PanelIconButton(target: PanelMetrics.back, reach: PanelMetrics.backReach)
            )
            .focused($backFocused)
            .onChange(of: backFocused) { player.backControlFocused = backFocused }
            .accessibilityFocused($readingBack)
            .accessibilityLabel("Back to search results")
            .accessibilityIdentifier("recall.search.timeline.back")
            .help("Back to search results")
            .padding(.top, PanelMetrics.tight)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.recent == nil ? "Timeline" : "Replay").font(.headline)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.quiet).lineLimit(1)
                }
            }
            .padding(.leading, -PanelMetrics.backReach.trailing)
            .allowsHitTesting(false)
            Spacer(minLength: 0)
            if let recent = player.recent {
                Picker(
                    "Replay length",
                    selection: Binding(get: { recent.seconds }, set: { player.chooseSpan($0) })
                ) {
                    ForEach(RecentReplay.spans, id: \.self) { span in
                        Text(RecentReplay.label(span)).tag(span)
                    }
                }
                .modifier(ThemeControl())
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!player.canShow)
                .accessibilityIdentifier("recall.search.timeline.span")
                .help("How far back to replay")
            }
            Button {
                player.expanded.toggle()
            } label: {
                Image(
                    systemName: player.expanded
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right"
                )
            }
            .buttonStyle(PanelIconButton())
            .focused($expandFocused)
            .onChange(of: expandFocused) { player.expandControlFocused = expandFocused }
            .accessibilityLabel(player.expanded ? "Shrink timeline" : "Expand timeline")
            .accessibilityIdentifier("recall.search.timeline.expand")
            .help(player.expanded ? "Shrink timeline" : "Expand timeline")
            Image(systemName: "lock.fill")
                .font(.caption)
                .foregroundStyle(.faint)
                .accessibilityLabel("Encrypted recording")
                .frame(width: PanelMetrics.control)
                .allowsHitTesting(false)
        }
        .padding(.leading, PanelMetrics.tight)
        .padding(.trailing, PanelMetrics.trailing)
        .frame(height: PanelMetrics.header)
        .background(PanelDragArea())
    }

    private var stage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.black.opacity(0.08))
            if let image = player.image, let label = player.frameAccessibilityLabel {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .accessibilityIdentifier("recall.search.timeline.frame")
                    .accessibilityLabel(Text(label))
            } else {
                switch player.frameStage {
                case .shown:
                    EmptyView()
                case .loading:
                    if let held = player.held {
                        Image(nsImage: held.image)
                            .resizable()
                            .scaledToFit()
                            .accessibilityHidden(true)
                    }
                    if !player.playing { LateSpinner() }
                case .failed:
                    ContentUnavailableView {
                        Label("Frame not shown", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(player.frameMessage ?? "Recall couldn’t load this frame.")
                    } actions: {
                        Button("Try Again") { player.retryFrame() }
                            .accessibilityIdentifier("recall.search.timeline.frame.retry")
                    }
                case .saving:
                    ContentUnavailableView {
                        Label(
                            player.recent == nil
                                ? "Looking for saved frames" : "Waiting for a saved screen",
                            systemImage: "hourglass"
                        )
                    } description: {
                        Text(
                            player.recent == nil
                                ? "Recall is checking whether frames for this part have been saved."
                                : "Recording is on. A new frame usually appears a few seconds after capture, unless the screen is still or shows something Recall leaves out."
                        )
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.saving")
                case .missing:
                    ContentUnavailableView {
                        Label(
                            player.recent == nil ? "No saved frame" : "Nothing saved here",
                            systemImage: "display"
                        )
                    } description: {
                        Text(missingText)
                    } actions: {
                        if player.canCheckAgain {
                            Button("Check Again") { player.checkAgain() }
                                .accessibilityIdentifier("recall.search.timeline.frame.check")
                        }
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.missing")
                case .speechOnly:
                    ContentUnavailableView {
                        Label("Speech only", systemImage: "waveform")
                    } description: {
                        Text(
                            player.recent == nil
                                ? "No screen moment is selected for this part of the timeline."
                                : "No screen was saved at this time. Speech plays on."
                        )
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.speech")
                case .checking:
                    ContentUnavailableView {
                        Label("Checking for saved screen", systemImage: "magnifyingglass")
                    } description: {
                        Text("Recall has not found a saved screen for this time yet.")
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.checking")
                case .paused:
                    ContentUnavailableView {
                        Label("Recording is paused", systemImage: "pause.circle")
                    } description: {
                        Text(pausedText)
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.paused")
                case .screenOff:
                    ContentUnavailableView {
                        Label(
                            "Screen video is off",
                            systemImage: "display.trianglebadge.exclamationmark"
                        )
                    } description: {
                        Text("Recall is not saving pictures of the screen now.")
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.off")
                case .screenFailed:
                    ContentUnavailableView {
                        Label(
                            "Problem saving the screen",
                            systemImage: "exclamationmark.triangle"
                        )
                    } description: {
                        Text(
                            "New screens may not be saved right now. Settings → Status says why."
                        )
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.problem")
                case .withheld:
                    ContentUnavailableView {
                        Label("Screen not shown", systemImage: "eye.slash")
                    } description: {
                        Text(player.localStatus?.message ?? "")
                    }
                    .accessibilityIdentifier("recall.search.timeline.frame.withheld")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.06)))
        .overlay(alignment: .bottomLeading) {
            if player.image != nil, let frame = player.frame {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    frameTime(frame.record.capturedAt, age: player.frameAge(at: tick.date))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(8)
                .accessibilityHidden(true)
            } else if player.frameStage == .loading, let held = player.held {
                Text(held.time, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(8)
                    .accessibilityHidden(true)
            } else if player.image != nil, let local = player.localPicture {
                localTime(local.capturedAt, age: player.localAge)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
    }

    private func frameTime(_ captured: Date, age: TimeInterval?) -> Text {
        guard let age, age >= 1 else {
            return Text(captured, format: .dateTime.hour().minute().second())
        }
        let ago = TimelineClock.elapsed(age)
        return Text("\(captured, format: .dateTime.hour().minute().second()) · \(ago) ago")
    }

    private func localTime(_ captured: Date, age: TimeInterval?) -> Text {
        let saved = Text(captured, format: .dateTime.hour().minute().second())
        guard let age, age >= 1 else { return Text("Local only · saved \(saved)") }
        return Text("Local only · saved \(saved) · \(Int(age)) s before this point")
    }

    private var pausedText: String {
        guard let last = player.lastFrameAt else {
            return "Nothing new is being saved. Resume recording from the Recall menu."
        }
        let time = last.formatted(date: .omitted, time: .standard)
        return "The last screen was saved at \(time). Resume recording from the Recall menu."
    }

    private var missingText: String {
        guard let recent = player.recent else {
            return "Recall has no screen frame for this part of the timeline."
        }
        if player.isLive, let last = player.lastFrameAt {
            let time = last.formatted(date: .omitted, time: .standard)
            return
                "No new screen since \(time). The screen may be idle or showing something Recall leaves out."
        }
        return "Recall saved no screen at this time in \(RecentReplay.phrase(recent.seconds))."
    }

    private func transcript(_ evidence: TimelineEvidence) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if let recent = player.recent, evidence.lines.isEmpty {
                        Label(
                            "Nothing saved in \(RecentReplay.phrase(recent.seconds)) yet.",
                            systemImage: "clock"
                        )
                        .font(.callout)
                        .foregroundStyle(.quiet)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .accessibilityIdentifier("recall.search.timeline.recent.empty")
                    }
                    ForEach(Array(evidence.lines.enumerated()), id: \.element.id) { index, line in
                        let current = line.source == player.currentLine
                        Button {
                            player.seek(toLine: line.source)
                        } label: {
                            row(line, current: current)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("recall.search.timeline.line.\(index)")
                        .accessibilityAddTraits(current ? .isSelected : [])
                        .id(line.source)
                    }
                    ForEach(evidence.unavailable) { missing in
                        Label(missing.reason.message, systemImage: missing.track.symbol)
                            .font(.callout)
                            .foregroundStyle(.quiet)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9)
                                    .strokeBorder(
                                        .primary.opacity(0.18),
                                        style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                                    )
                            )
                            .help(missing.time.formatted(date: .abbreviated, time: .standard))
                    }
                }
            }
            .onChange(of: player.currentLine, initial: true) {
                if let current = player.currentLine { proxy.scrollTo(current, anchor: .center) }
            }
            .onChange(of: player.window.map { Int($0.duration.rounded()) }) {
                if let current = player.currentLine { proxy.scrollTo(current, anchor: .center) }
            }
        }
        .accessibilityLabel(player.recent == nil ? "Selected moments" : "Recent moments")
    }

    private func row(_ line: TimelineLine, current: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: line.source.track.symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        glass == nil
                            ? AnyShapeStyle(line.source.track.color) : AnyShapeStyle(.primary)
                    )
                    .accessibilityHidden(true)
                Text(line.title).font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text(line.start, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.quiet)
            Text(
                line.text.isEmpty
                    ? "No text was captured for this moment."
                    : line.gist.isEmpty ? line.text : line.gist
            )
            .font(.callout)
            .lineLimit(line.source.track == .screen ? 4 : 8)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if player.silent.contains(line.source) {
                Label(
                    player.unreached.contains(line.source)
                        ? OpeningProblem.unreachedAudio(.openTimelineAgain) : OpeningProblem.audio,
                    systemImage: "speaker.slash"
                )
                .font(.caption)
                .foregroundStyle(.quiet)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(
            current
                ? AnyShapeStyle(ThemeFill(plain: 0.16))
                : AnyShapeStyle(Color.primary.opacity(0.04)),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            if glass != nil, current {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(glass.accent.opacity(0.75))
            }
        }
        .contentShape(Rectangle())
    }

    private func controls(_ evidence: TimelineEvidence) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Button {
                    player.togglePlayback()
                } label: {
                    Image(systemName: player.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 13))
                        .frame(width: 30, height: 30)
                }
                .modifier(ThemeProminent(isRound: true))
                .buttonBorderShape(.circle)
                .accessibilityLabel(player.playing ? "Pause" : "Play selected moments")
                .accessibilityIdentifier("recall.search.timeline.play")
                Text(
                    "\(TimelineClock.elapsed(player.offset)) / "
                        + TimelineClock.elapsed(evidence.selection.length)
                )
                .font(.callout.monospacedDigit())
                .fixedSize()
                if let place = player.place {
                    Text(place.time, format: .dateTime.hour().minute().second())
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.quiet)
                        .fixedSize()
                        .accessibilityIdentifier("recall.search.timeline.time")
                }
                if player.preparing { ProgressView().controlSize(.small) }
                if player.hasSpeech { soundButton }
                TimelineKeyHints(
                    full: [.init("space", "Play"), .init("← →", "Scrub"), .init("↑ ↓", "Moment")]
                        + [.init("F", "Expand")] + soundHint + [.init("esc", "Back")],
                    short: [.init("space", "Play")] + soundHint + [.init("esc", "Back")]
                )
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 6)
            }
            .modifier(ThemeWords())
            TimelineSoundNotes(player: player).modifier(ThemeWords())
            MomentTimelineTracks(
                evidence: evidence,
                offset: player.offset,
                silent: player.silent,
                seek: player.seek(to:),
                step: player.step(by:)
            )
        }
        .padding(.horizontal, PanelMetrics.edge).padding(.vertical, 10)
    }

    private var soundButton: some View {
        let on = player.sound == .on
        let asking = player.sound == .asking
        return Button(action: player.toggleSound) {
            Label(
                on ? "Sound On" : "Muted",
                systemImage: on ? "speaker.wave.2.fill" : "speaker.slash"
            )
        }
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(
            on ? "Mute timeline sound" : asking ? "Cancel sound warning" : "Turn on timeline sound"
        )
        .soundTrigger(asking: asking, action: player.toggleSound) {
            player.soundControlFocused = $0
        }
        .accessibilityIdentifier("recall.search.timeline.sound")
        .help(
            on
                ? "Mute the timeline"
                : asking ? "Cancel the sound warning" : "Play the selected speech out loud"
        )
    }

    private func recentControls(_ evidence: TimelineEvidence, recent: RecentReplay)
        -> some View
    {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    replayButton(recent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            player.isLive ? tick.date : player.clock ?? tick.date,
                            format: .dateTime.hour().minute().second()
                        )
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .accessibilityIdentifier("recall.search.timeline.time")
                        liveState(at: tick.date)
                    }
                    .frame(minWidth: 112, alignment: .leading)
                    .fixedSize()
                    if player.preparing { ProgressView().controlSize(.small) }
                    if player.hasSpeech { soundButton }
                    TimelineKeyHints(
                        full: [replayHint, .init("← →", "Scrub"), .init("L", "Live")]
                            + soundHint + [.init("esc", "Back")],
                        short: [replayHint, .init("L", "Live")] + soundHint + [.init("esc", "Back")]
                    )
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 6)
                }
                .modifier(ThemeWords())
                TimelineSoundNotes(player: player).modifier(ThemeWords())
                recentNote(recent, at: tick.date).modifier(ThemeWords())
                if evidence.selection.stretches.isEmpty {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(
                            .primary.opacity(0.25),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                        )
                        .frame(height: 30)
                        .accessibilityHidden(true)
                } else {
                    MomentTimelineTracks(
                        evidence: evidence,
                        offset: player.offset,
                        silent: player.silent,
                        seek: player.seek(to:),
                        step: player.step(by:)
                    )
                }
            }
        }
        .padding(.horizontal, PanelMetrics.edge).padding(.vertical, 10)
    }

    private func replayButton(_ recent: RecentReplay) -> some View {
        let label =
            player.playing
            ? "Pause"
            : player.isLive ? "Replay \(RecentReplay.phrase(recent.seconds))" : "Play"
        return Button {
            player.togglePlayback()
        } label: {
            Image(
                systemName: player.playing
                    ? "pause.fill" : player.isLive ? "gobackward" : "play.fill"
            )
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 40, height: 40)
        }
        .modifier(ThemeProminent(isRound: true))
        .buttonBorderShape(.circle)
        .disabled(!player.hasRecentContent)
        .accessibilityLabel(label)
        .accessibilityIdentifier("recall.search.timeline.play")
        .help(label)
    }

    @ViewBuilder
    private func liveState(at now: Date) -> some View {
        if player.isLive {
            HStack(spacing: 6) {
                Label("Live", systemImage: "circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ThemeInk(role: .recording))
                    .accessibilityIdentifier("recall.search.timeline.live")
                switch player.captureState {
                case .paused:
                    Text("recording paused").font(.caption)
                case .screenOff:
                    Text("screen video off").font(.caption)
                case .screenFailed where player.frameAge(at: now) == nil:
                    Text("problem saving the screen").font(.caption)
                case .recording, .screenFailed, nil:
                    if let age = player.frameAge(at: now), age >= RecentReplay.savingLag {
                        Text("screen \(TimelineClock.elapsed(age)) old")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.quiet)
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                Text("\(TimelineClock.elapsed(player.behind(at: now) ?? 0)) behind live")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.quiet)
                Button("Go Live", action: player.goLive)
                    .controlSize(.small)
                    .accessibilityIdentifier("recall.search.timeline.golive")
                    .help("Jump to now and follow along")
            }
        }
    }

    @ViewBuilder
    private func recentNote(_ recent: RecentReplay, at now: Date) -> some View {
        if let stale = player.staleSince {
            Label {
                Text(
                    "Recall could not check for changes since \(stale.formatted(date: .omitted, time: .standard)). Showing what was already loaded."
                )
            } icon: {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(ThemeInk(role: .warningText))
            }
            .font(.caption)
            .accessibilityIdentifier("recall.search.timeline.recent.stale")
        } else if !player.hasRecentContent {
            HStack(spacing: 8) {
                Text("Nothing to replay from \(RecentReplay.phrase(recent.seconds)) yet.")
                    .font(.callout)
                    .foregroundStyle(.quiet)
                if let wider = recent.wider {
                    Button("Show \(RecentReplay.phrase(wider))") { player.chooseSpan(wider) }
                        .controlSize(.small)
                        .accessibilityIdentifier("recall.search.timeline.span.wider")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recall.search.timeline.recent.nothing")
        } else if player.awaitingSpeech(at: now) {
            Label("Speech can take a few seconds to appear.", systemImage: "waveform")
                .font(.caption)
                .foregroundStyle(.quiet)
                .accessibilityIdentifier("recall.search.timeline.recent.speech")
        }
    }

    private var replayHint: TimelineKeyHints.Hint {
        .init("space", player.isLive ? "Replay" : "Play")
    }

    private var soundHint: [TimelineKeyHints.Hint] {
        player.hasSpeech ? [.init("M", "Sound")] : []
    }
}

private struct LateSpinner: View {
    @State private var late = false

    var body: some View {
        ProgressView()
            .opacity(late ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { late = true }
            }
    }
}
