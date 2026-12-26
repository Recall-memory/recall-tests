nonisolated enum MeetingDoubt: String, CaseIterable, Sendable {
    case soundList = "the list of sound programs could not be read twice in a row"
    case namelessProgram = "a program that uses sound had no ID"
    case otherMicrophone = "another program used a microphone"
    case callAppLookup = "the call app was not found by its process"
    case powerList = "the list of power assertions could not be read"
    case powerEntry = "a power assertion was incomplete"
    case changedPrograms = "the call app's sound changed between two readings"
    case changedSign = "the call's own sign changed between two readings"
    case slow = "the answer took a second or more"
    case callAppQuiet = "the call app used no microphone but was not finished"
    case severalCalls = "more than one call program used sound"
    case missingSign = "the call's own sign was missing or unusual"
    case otherCall = "the call was not the accepted one"

    var mayPass: Bool {
        switch self {
        case .soundList, .namelessProgram, .otherMicrophone, .callAppLookup, .powerList,
            .powerEntry, .changedPrograms, .changedSign, .slow:
            true
        case .callAppQuiet, .severalCalls, .missingSign, .otherCall: false
        }
    }
}
