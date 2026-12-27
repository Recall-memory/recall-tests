import Foundation

public struct RecordingState: Equatable, Codable, Sendable {
    public var paused: Bool {
        didSet {
            pausedUntil = nil
            pauseIsUnknown = false
            pauseIsUnsaved = false
        }
    }
    public var pausedUntil: Date?
    public var callMode: Bool
    public var visualRecordEnabled: Bool {
        didSet { videoIsUnknown = false }
    }
    public var discardBuffersRequestedAt: Date?
    public var simulation: SimulationRequest?
    public var request: AppRequest?
    public var updateStop: UpdateStopRequest?
    public var isAway = false
    public var screenAway = false
    public private(set) var pauseIsUnknown = false
    public private(set) var videoIsUnknown = false
    public private(set) var microphoneIsUnknown = false
    public private(set) var pauseIsUnsaved = false
    private var microphoneChoice: Bool?
    private var trial: VisualTrial?
    private var ownWindowChoice: OwnWindowRecording?
    private var ownWindowMore: Bool?

    public var microphoneEnabled: Bool {
        get { microphoneChoice ?? !microphoneIsUnknown }
        set {
            microphoneChoice = newValue
            microphoneIsUnknown = false
        }
    }

    public var ownWindows: OwnWindowRecording {
        get { ownWindowChoice ?? .off }
        set { ownWindowChoice = newValue == .off ? nil : newValue }
    }

    public var ownWindowsMore: Bool {
        get { ownWindowMore ?? false }
        set { ownWindowMore = newValue ? true : nil }
    }

    public var visualTrial: VisualTrial {
        get { trial ?? .off }
        set { trial = newValue == .off ? nil : newValue }
    }

    public init(
        paused: Bool = false,
        callMode: Bool = false,
        visualRecordEnabled: Bool = true,
        discardBuffersRequestedAt: Date? = nil,
        pausedUntil: Date? = nil
    ) {
        self.paused = paused
        self.pausedUntil = pausedUntil
        self.callMode = callMode
        self.visualRecordEnabled = visualRecordEnabled
        self.discardBuffersRequestedAt = discardBuffersRequestedAt
    }

    public init(from decoder: Decoder) throws {
        let defaults = RecordingState()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let savedPause = try container.decodeIfPresent(Bool.self, forKey: .paused)
        paused = savedPause ?? true
        pauseIsUnknown = savedPause == nil
        callMode = try container.decodeIfPresent(Bool.self, forKey: .callMode) ?? defaults.callMode
        let savedVideo = try container.decodeIfPresent(Bool.self, forKey: .visualRecordEnabled)
        visualRecordEnabled = savedVideo ?? false
        videoIsUnknown = savedVideo == nil
        microphoneChoice = try container.decodeIfPresent(Bool.self, forKey: .microphoneChoice)
        microphoneIsUnknown =
            microphoneChoice == nil
            && (savedVideo == nil || container.contains(.microphoneChoice))
        discardBuffersRequestedAt = try container.decodeIfPresent(
            Date.self,
            forKey: .discardBuffersRequestedAt
        )
        let end = try container.decodeIfPresent(Date.self, forKey: .pausedUntil)
        pausedUntil = savedPause == nil ? nil : end
        simulation = try container.decodeIfPresent(SimulationRequest.self, forKey: .simulation)
        request = try container.decodeIfPresent(AppRequest.self, forKey: .request)
        updateStop = try? container.decodeIfPresent(UpdateStopRequest.self, forKey: .updateStop)
        visualTrial = (try? container.decodeIfPresent(VisualTrial.self, forKey: .trial)) ?? .off
        ownWindows =
            (try? container.decodeIfPresent(OwnWindowRecording.self, forKey: .ownWindowChoice))
            ?? .off
        ownWindowsMore =
            (try? container.decodeIfPresent(Bool.self, forKey: .ownWindowMore)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if !pauseIsUnknown {
            try container.encode(paused, forKey: .paused)
            try container.encodeIfPresent(pausedUntil, forKey: .pausedUntil)
        }
        try container.encode(callMode, forKey: .callMode)
        if !videoIsUnknown {
            try container.encode(visualRecordEnabled, forKey: .visualRecordEnabled)
        }
        if let microphoneChoice {
            try container.encode(microphoneChoice, forKey: .microphoneChoice)
        } else if microphoneIsUnknown, !videoIsUnknown {
            try container.encodeNil(forKey: .microphoneChoice)
        }
        try container.encodeIfPresent(discardBuffersRequestedAt, forKey: .discardBuffersRequestedAt)
        try container.encodeIfPresent(simulation, forKey: .simulation)
        try container.encodeIfPresent(request, forKey: .request)
        try container.encodeIfPresent(updateStop, forKey: .updateStop)
        try container.encodeIfPresent(trial, forKey: .trial)
        try container.encodeIfPresent(ownWindowChoice, forKey: .ownWindowChoice)
        try container.encodeIfPresent(ownWindowMore, forKey: .ownWindowMore)
    }

    public static let unreadable: RecordingState = {
        var state = RecordingState(paused: true)
        state.microphoneEnabled = false
        return state
    }()

    package static let notSaved: RecordingState = {
        var state = RecordingState(paused: true, visualRecordEnabled: false)
        state.pauseIsUnknown = true
        state.videoIsUnknown = true
        state.microphoneIsUnknown = true
        return state
    }()

    package var afterFailedRead: RecordingState {
        var state = RecordingState.notSaved
        state.microphoneChoice = microphoneChoice
        state.microphoneIsUnknown = microphoneIsUnknown
        return state
    }

    package var isIncomplete: Bool { pauseIsUnknown || videoIsUnknown || microphoneIsUnknown }

    package var reported: RecordingState {
        var state = self
        if microphoneIsUnknown { state.microphoneEnabled = false }
        state.pauseIsUnknown = false
        state.videoIsUnknown = false
        return state
    }

    package func filled(from last: RecordingState?) -> RecordingState {
        guard let last else { return self }
        var state = self
        if pauseIsUnknown {
            state.paused = last.paused
            state.pausedUntil = last.pausedUntil
            state.pauseIsUnknown = last.pauseIsUnknown
        }
        if videoIsUnknown {
            state.visualRecordEnabled = last.visualRecordEnabled
            state.videoIsUnknown = last.videoIsUnknown
        }
        let isRestored = isComplete && last.videoIsUnknown && last.microphoneChoice == nil
        if microphoneChoice == nil, !isRestored {
            state.microphoneChoice = last.microphoneChoice
            state.microphoneIsUnknown = last.microphoneIsUnknown
        }
        return state.storable
    }

    private var isComplete: Bool { !videoIsUnknown && !microphoneIsUnknown }

    package var storable: RecordingState {
        guard videoIsUnknown, microphoneChoice == nil else { return self }
        var state = self
        state.microphoneIsUnknown = true
        return state
    }

    package func keepsPause(until end: Date?) -> Bool {
        paused && !pauseIsUnknown
            && (pausedUntil ?? .distantFuture) >= (end ?? .distantFuture)
    }

    package func held(until end: Date?) -> RecordingState {
        guard !keepsPause(until: end) else { return self }
        var state = self
        state.paused = true
        state.pausedUntil = end
        state.pauseIsUnsaved = true
        return state
    }

    package var withSavedPause: RecordingState {
        var state = self
        state.pauseIsUnsaved = false
        return state
    }

    package func knowsMore(than other: RecordingState) -> Bool {
        (other.pauseIsUnknown && !pauseIsUnknown) || (other.videoIsUnknown && !videoIsUnknown)
            || other.microphoneChoice == nil
                && (microphoneChoice != nil || microphoneIsUnknown != other.microphoneIsUnknown)
    }

    public func timedPauseIsOver(at now: Date) -> Bool {
        guard paused, let pausedUntil else { return false }
        return now >= pausedUntil
    }

    package mutating func useNewInstallDefaults() {
        if videoIsUnknown { visualRecordEnabled = true }
        microphoneIsUnknown = false
    }

    package mutating func pause(until end: Date) {
        paused = true
        pausedUntil = end
    }

    package func recordsMore(than old: RecordingState) -> Bool {
        let end = pausedUntil ?? .distantFuture
        let oldEnd = old.pausedUntil ?? .distantFuture
        if old.paused, !paused || end < oldEnd { return true }
        if callMode, !old.callMode { return true }
        if visualRecordEnabled, !old.visualRecordEnabled { return true }
        if microphoneEnabled, !old.microphoneEnabled { return true }
        for marking in [false, true]
        where ownWindows.records(marking: marking) && !old.ownWindows.records(marking: marking) {
            return true
        }
        if ownWindowsMore, !old.ownWindowsMore { return true }
        let trial = visualTrial
        let oldTrial = old.visualTrial
        if trial.steadySampling, !oldTrial.steadySampling { return true }
        if trial.saveEveryWindow, !oldTrial.saveEveryWindow { return true }
        return trial.keepUnreadAddressLocally && !oldTrial.keepUnreadAddressLocally
    }

    public var isStopped: Bool { paused || isAway }

    public var recordsMicrophone: Bool { !isStopped && microphoneEnabled }

    public var recordsSystemAudio: Bool { !isStopped && callMode }

    public var recordsScreen: Bool { !isStopped && !screenAway }

    public var recordsScreenPixels: Bool { recordsScreen && visualRecordEnabled }

    package static func knows(_ name: String) -> Bool { CodingKeys(stringValue: name) != nil }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case paused, callMode, visualRecordEnabled, discardBuffersRequestedAt, pausedUntil
        case simulation, request, updateStop
        case microphoneChoice = "microphone"
        case trial = "visualTrial"
        case ownWindowChoice = "ownWindows"
        case ownWindowMore = "ownWindowsMore"
    }
}
