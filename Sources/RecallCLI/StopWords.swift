import Foundation
import RecallKit

enum StopWords {
    static func early(_ stop: CommandSwitches.Stop) -> String {
        "Stopped early, because \(reason(stop))."
    }

    static func waiting(_ stop: CommandSwitches.Stop) -> String {
        "Saving nothing for now, because \(reason(stop))."
    }

    static func nothing(_ stop: CommandSwitches.Stop) -> String {
        "Nothing was recorded, because \(reason(stop))."
    }

    private static func reason(_ stop: CommandSwitches.Stop) -> String {
        switch stop {
        case .paused: "Recall is paused"
        case .locked: "the screen is locked or another user is active"
        case .displayAsleep: "the display is asleep"
        case .microphoneOff: "the microphone is turned off in Recall"
        }
    }
}

struct NothingRecorded: Error, CustomStringConvertible {
    let stop: CommandSwitches.Stop

    var description: String { StopWords.nothing(stop) }
}
