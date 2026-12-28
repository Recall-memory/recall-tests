import Foundation
import RecallCore
import RecallKit

enum ControlAction: Equatable {
    case pause
    case resume
    case togglePause
    case pauseFor(minutes: Int)
    case toggleCallMode
    case toggleMicrophone
    case keepMicrophoneOff
    case toggleVisualRecord
    case keepVisualRecordOff
    case toggleSteadySampling
    case toggleKeepUnreadAddressLocally
    case saveEveryWindow(Bool)
    case recordOwnWindows(OwnWindowRecording)
    case recordMoreOwnWindows(Bool)
}

enum MenuAction: Equatable {
    case control(ControlAction)
    case deleteLast(minutes: Int)
    case confirmDate(DateJump)
    case keepOldRecordings(DateJump)
    case remoteMCP
    case openAIApps
    case browserAudioSettings
    case requestPermissions
    case openSettings
    case settings(SettingsSection)
    case chooseUpdates
    case explainOtherCopy
    case openDataFolder
    case openSearchPage
    case openRecentReplay
    case copyContext
    case replyToMeeting(MeetingOffer, Bool)
    case stopMeeting(UUID)
    case reviewMeeting(MeetingReview)
    case beginContextRange
    case copyContextRange
    case cancelContextRange
    case sharePictures(PictureRangeApp)
    case stopSharingPictures
    case pinFrontWindow
    case setAppHide(FrontApp, AppHideDuration?)
    case setNeverRecorded(ExclusionEntry, Bool)
    case record(RecordChoice)
    case sawRecordChoice
    case toggleLocalServer
    case toggleScreenImages
    case toggleGoogleDrive
    case signInToGoogleDrive
    case copyGoogleDriveDetails
    case connectGoogleDrive
    case openPrivacyPolicy
    case toggleFullBackup
    case retryTurningOff
    case leaveBackupCopy
    case removeOldMacsBackup
    case backUpNow
    case restoreFromDrive
    case updateNow(UUID)
    case checkLocalUpdate
    case checkForUpdates
    case setUpdateConsent(UpdateConsent)
    case updateAppNow
    case cancelAppUpdate
    case connectClaude
    case finishSetup
    case retry
    case quit
    case quitClosingConnections
}

extension MenuAction {
    var worksBehindMessage: Bool {
        switch self {
        case .control(.pause), .control(.resume), .control(.togglePause), .control(.pauseFor),
            .stopSharingPictures:
            true
        default: false
        }
    }
}

struct FrontApp: Equatable {
    var name: String
    var bundleID: String
}

enum MenuEntry: Equatable {
    case info(String)
    case button(MenuButton)
    case separator
    case submenu(String, [MenuEntry])
}

struct MenuButton: Equatable {
    var title: String
    var action: MenuAction
    var isChecked = false
    var isEnabled = true
    var shortcut: HotKeyCombo?
}
