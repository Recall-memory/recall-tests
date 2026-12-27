import RecallCore
import RecallKit
import RecallStorage
import SwiftUI

@MainActor
struct MomentDetail: View {
    @Environment(\.glass) private var glass
    let item: RecallKit.SearchItem
    let context: CaptureContext
    var request: SearchRequest?
    let canAccess: @MainActor () -> Bool
    let onBack: () -> Void
    var onTimeline: (() -> Void)?
    var onCopy: () -> Void = {}
    var copied: SearchPanelModel.CopyNotice?
    var onStep: (Int) -> Void = { _ in }
    var canStep: (Int) -> Bool = { _ in false }
    var offloaded: OffloadedMedia?
    var audio: @MainActor () -> AudioCapture = { .unknown }
    var onPlayer: (MomentDetailModel) -> Void = { _ in }

    @State private var model = MomentDetailModel()
    @Environment(\.accessibilityReduceMotion) private var still

    private var title: String {
        switch item.source {
        case .screen(let moment): moment.windowTitle.isEmpty ? moment.appName : moment.windowTitle
        case .audio(let record): record.speaker ?? "Audio moment"
        }
    }

    private var identity: String {
        switch item.source {
        case .screen(let moment): "screen-\(moment.id)"
        case .audio(let record):
            "audio-\(record.id.map(String.init) ?? record.startedAt.description)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.modifier(ThemeWords())
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if model.loading {
                            ProgressView("Opening moment…")
                                .frame(maxWidth: .infinity, minHeight: 220)
                        } else if let message = model.message {
                            Label(message, systemImage: "clock.badge.exclamationmark")
                                .foregroundStyle(.quiet)
                        } else if model.canShowDetails {
                            switch item.source {
                            case .screen(let moment):
                                screenPreview
                                textSection("Captured text", text: moment.text)
                            case .audio(let record):
                                spokenScreen
                                audioPlayer(record: record)
                                textSection("Transcript", text: record.text)
                            }
                            surrounding
                        }
                    }
                    .modifier(ThemeWords())
                    .padding(PanelMetrics.edge)
                }
                .modifier(ThemeRimSpace())
                .onChange(of: model.matchJumps) {
                    Task { proxy.scrollTo(MatchedText.mark, anchor: .center) }
                }
            }
        }
        .tint(glass == nil ? RecallPalette.accent : glass.control)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .soundConfirmation(
            request: model.pendingSound,
            identifier: "recall.search.sound",
            answer: model.answerSound
        )
        .onAppear { onPlayer(model) }
        .task(id: identity) {
            await model.load(
                item: item,
                context: context,
                request: request,
                offloaded: offloaded,
                canAccess: canAccess,
                audio: audio
            )
        }
        .task(id: identity) { await model.watch(item: item, context: context) }
        .task(id: model.scrubRevision) { [revision = model.scrubRevision] in
            guard let revision, revision == model.scrubRevision, model.frame != nil, canAccess()
            else { return }
            await model.loadFrame(context: context)
        }
        .onDisappear { model.stop() }
    }

    private var header: some View {
        HStack(spacing: PanelMetrics.gap) {
            Button {
                model.stop()
                onBack()
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(PanelIconButton(target: PanelMetrics.back))
            .accessibilityLabel("Back to search results")
            .help("Back to search results")
            .padding(.trailing, PanelMetrics.tight - PanelMetrics.gap)
            if model.message == nil, canAccess() {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    HStack(spacing: 6) {
                        if case .screen(let moment) = item.source {
                            Text(moment.appName)
                            Text("·")
                        }
                        Text(
                            item.time,
                            format: .dateTime.month(.abbreviated).day().hour().minute().second()
                        )
                        .accessibilityIdentifier("recall.search.time")
                    }
                    .font(.caption)
                    .foregroundStyle(.quiet)
                }
                .allowsHitTesting(false)
                .background(PanelDragArea(help: title))
                Spacer(minLength: 0)
                if model.canShowMatch { matchButton }
                if let onTimeline {
                    Button(action: onTimeline) {
                        Label("Timeline", systemImage: "timeline.selection")
                    }
                    .fixedSize()
                    .tint(.secondary)
                    .help("Show what happened around this moment (⌘R)")
                    .accessibilityLabel("Show in Timeline")
                    .accessibilityIdentifier("recall.search.detail.timeline")
                }
                HStack(spacing: 0) {
                    Button {
                        onStep(-1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(!canStep(-1))
                    .help("Previous result (↑)")
                    .accessibilityLabel("Previous result")
                    .accessibilityIdentifier("recall.search.detail.previous")
                    Button {
                        onStep(1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(!canStep(1))
                    .help("Next result (↓)")
                    .accessibilityLabel("Next result")
                    .accessibilityIdentifier("recall.search.detail.next")
                }
                .buttonStyle(PanelIconButton())
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.faint)
                    .accessibilityLabel("Encrypted recording")
                    .frame(width: PanelMetrics.control)
                    .allowsHitTesting(false)
            } else {
                Text("Moment").font(.headline).allowsHitTesting(false)
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, PanelMetrics.tight)
        .padding(.trailing, PanelMetrics.trailing)
        .frame(height: PanelMetrics.header)
        .background(PanelDragArea())
    }

    private var matchButton: some View {
        let count = model.matches.stops.count
        return HStack(spacing: 8) {
            if count > 1 {
                Text(model.match.map { "\($0 + 1) of \(count)" } ?? "\(count) matches")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.quiet)
                    .accessibilityIdentifier("recall.search.match.count")
                    .allowsHitTesting(false)
            }
            Button {
                model.showNextMatch()
            } label: {
                Text(model.match != nil && count > 1 ? "Next match ↩" : "Go to match ↩")
            }
            .help("Go to the words you searched for (Return)")
            .accessibilityLabel(
                model.match != nil && count > 1 ? "Next match" : "Go to match"
            )
            .accessibilityIdentifier("recall.search.match")
        }
        .fixedSize()
    }

    private var screenPreview: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.black.opacity(0.08))
                if let image = model.image, let label = model.frameAccessibilityLabel {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityIdentifier("recall.search.frame")
                        .accessibilityLabel(Text(label))
                } else if model.waitingForFrames {
                    Label(
                        "Checking for a preview. Recent recordings can take a few minutes to appear.",
                        systemImage: "clock"
                    )
                    .font(.callout)
                    .foregroundStyle(.quiet)
                    .padding()
                } else if model.frameLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView {
                        Label("Preview unavailable", systemImage: "display")
                    } description: {
                        Text(model.previewMessage ?? "No saved preview for this moment.")
                    }
                }
            }
            .frame(height: model.waitingForFrames && model.match == nil ? 76 : 232)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.06)))
            if let frames = model.snapshot?.frames, !frames.isEmpty {
                HStack(spacing: 12) {
                    Text(MomentDetailModel.frameCaption)
                        .font(.caption)
                        .foregroundStyle(.quiet)
                        .accessibilityHidden(true)
                    Slider(
                        value: Binding(
                            get: { Double(model.frameIndex) },
                            set: { model.scrub(to: Int($0.rounded())) }
                        ),
                        in: 0...Double(max(1, frames.count - 1)),
                        step: 1
                    )
                    .disabled(frames.count < 2)
                    .accessibilityLabel("Nearby frames")
                    .accessibilityIdentifier("recall.search.slider")
                    .accessibilityValue(
                        model.frame?.capturedAt.formatted(date: .omitted, time: .standard) ?? ""
                    )
                    if let frame = model.frame {
                        Text(frame.capturedAt, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.quiet)
                    }
                }
            }
        }
    }

    private var spokenScreen: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.black.opacity(0.08))
                if let image = model.image, let label = model.screenAccessibilityLabel {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityIdentifier("recall.search.frame")
                        .accessibilityLabel(Text(label))
                } else if model.waitingForFrames {
                    Label(
                        "Checking for a saved screen. Recent recordings can take a few minutes to appear.",
                        systemImage: "clock"
                    )
                    .font(.callout)
                    .foregroundStyle(.quiet)
                    .padding()
                } else if model.frameLoading
                    || (model.screen == nil && model.previewMessage == nil)
                {
                    ProgressView()
                } else {
                    Label(
                        model.previewMessage
                            ?? (model.screen?.frames.isEmpty == false
                                ? "No saved frame at this point in the speech."
                                : "No saved frame during this speech."),
                        systemImage: "display"
                    )
                    .font(.callout)
                    .foregroundStyle(.quiet)
                    .padding()
                }
            }
            .frame(
                height: model.screen?.frames.isEmpty == false || model.localPicture != nil
                    ? 232 : 76
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.06)))
            if model.image != nil, let saved = model.screenSaved {
                let age = Int(model.screenAge ?? 0)
                let kind = model.localPicture == nil ? "Saved" : "Local only · saved"
                Group {
                    if age >= 1 {
                        Text(
                            "\(kind) \(saved, format: .dateTime.hour().minute().second()) · \(age) s before this point"
                        )
                    } else {
                        Text("\(kind) \(saved, format: .dateTime.hour().minute().second())")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.quiet)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recall.search.screen")
    }

    private func audioPlayer(record: TranscriptRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(record.stream == .mic ? "Microphone" : "System audio", systemImage: "waveform")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.quiet)
            if let range = model.audioRange {
                HStack(spacing: 16) {
                    Button {
                        model.togglePlayback()
                    } label: {
                        Image(systemName: model.playing ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 42, height: 42)
                    }
                    .modifier(ThemeProminent(isRound: true))
                    .tint(glass.control)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(model.playing ? "Pause audio" : "Play matching audio")
                    .soundTrigger(asking: model.sound == .asking, action: model.togglePlayback)
                    .accessibilityIdentifier("recall.search.play")
                    VStack(spacing: 6) {
                        Slider(
                            value: Binding(get: { model.position }, set: { model.seek(to: $0) }),
                            in: range
                        )
                        .accessibilityLabel("Audio position")
                        .accessibilityIdentifier("recall.search.audio")
                        HStack {
                            Text(
                                record.startedAt.addingTimeInterval(
                                    model.position - range.lowerBound
                                ),
                                format: .dateTime.hour().minute().second()
                            )
                            Spacer()
                            Text(
                                Duration.seconds(range.upperBound - range.lowerBound)
                                    .formatted(.time(pattern: .minuteSecond))
                            )
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.quiet)
                    }
                }
                .soundControlGroup()
                if model.playing, let status = model.soundPlan?.status, !status.isEmpty {
                    Text(status.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.quiet)
                        .accessibilityIdentifier("recall.search.sound.status")
                }
            } else {
                Label(model.audioMessage ?? "Opening audio…", systemImage: "speaker.slash")
                    .font(.callout)
                    .foregroundStyle(.quiet)
            }
        }
        .padding(18)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }

    private func textSection(_ heading: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(heading).font(.subheadline.weight(.semibold)).foregroundStyle(.quiet)
                Spacer(minLength: 0)
                if !text.isEmpty {
                    Button(action: onCopy) {
                        Label(
                            copied?.text ?? "Copy",
                            systemImage: copied.map {
                                $0.worked ? "checkmark" : "exclamationmark.triangle"
                            } ?? "doc.on.doc"
                        )
                        .contentTransition(still ? .identity : .symbolEffect(.replace))
                    }
                    .controlSize(.small)
                    .help("Copy all of this text (⌘C)")
                    .accessibilityLabel("Copy all text")
                    .accessibilityIdentifier("recall.search.detail.copy")
                }
            }
            MatchedText(
                text: text.isEmpty ? "No text was captured for this moment." : text,
                matches: text.isEmpty ? SearchMatches() : model.matches,
                current: model.match,
                layout: text.isEmpty ? nil : model.captured
            )
            .equatable()
        }
    }

    @ViewBuilder private var surrounding: some View {
        if let snapshot = model.snapshot {
            let moments = snapshot.moments.filter {
                if case .screen(let selected) = item.source { return $0.id != selected.id }
                return true
            }
            let transcripts = snapshot.nearbyTranscripts(for: item)
            if !moments.isEmpty || !transcripts.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Around this moment")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.quiet)
                    ForEach(Array(moments.prefix(4))) { moment in
                        nearbyRow(
                            time: moment.timestamp,
                            title: moment.appName,
                            text: moment.windowTitle.isEmpty ? moment.text : moment.windowTitle,
                            icon: "macwindow"
                        )
                    }
                    ForEach(Array(transcripts.prefix(4).enumerated()), id: \.offset) {
                        _,
                        transcript in
                        nearbyRow(
                            time: transcript.startedAt,
                            title: transcript.speaker ?? "Audio",
                            text: transcript.text,
                            icon: "waveform"
                        )
                    }
                }
            }
        }
    }

    private func nearbyRow(time: Date, title: String, text: String, icon: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.quiet)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).font(.callout.weight(.medium))
                    Spacer()
                    Text(time, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(.quiet)
                }
                Text(text).font(.callout).foregroundStyle(.quiet).lineLimit(2)
            }
        }
    }
}
