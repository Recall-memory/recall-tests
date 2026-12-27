import RecallKit
import Testing

struct QuitDuringDeletionTests {
    @Test func aQuitWithoutADeleteGoesOn() {
        #expect(QuitDuringDeletion().answer == .quit)
        #expect(QuitDuringDeletion(isLogoutOrShutdown: true).answer == .quit)
    }

    @Test func aQuitWaitsForARunningDeleteOnce() {
        #expect(QuitDuringDeletion(isDeleting: true).answer == .waitForDeletion)
        #expect(QuitDuringDeletion(isDeleting: true, isWaiting: true).answer == .keepWaiting)
    }

    @Test func aFailedDeleteIsToldBeforeASecondQuitGoesOn() {
        #expect(QuitDuringDeletion(isWaiting: true).answer == .keepWaiting)
        #expect(QuitDuringDeletion(hasQuestionOpen: true).answer == .showQuestion)
    }

    @Test func aLateDeleteLetsASecondQuitThroughWhileItsMessageIsStillOpen() {
        var quit = QuitDuringDeletion(isDeleting: true, asksToQuitAnyway: true)
        #expect(quit.answer == .keepWaiting)
        quit.isDeleting = false
        #expect(quit.answer == .quit)
        quit.isLogoutOrShutdown = true
        #expect(quit.answer == .quit)
    }

    @Test func aDeleteGoesOnDuringALogout() {
        for isWaiting in [false, true] {
            let quit = QuitDuringDeletion(
                isDeleting: true,
                isWaiting: isWaiting,
                isLogoutOrShutdown: true
            )
            #expect(quit.answer == .goOnDeleting)
        }
    }

    @Test func aLogoutGoesOnIfOnlyTheScrubIsLeft() {
        var quit = QuitDuringDeletion(
            isDeleting: true,
            onlyScrubs: true,
            isLogoutOrShutdown: true
        )
        #expect(quit.answer == .quit)
        quit.isWaiting = true
        #expect(quit.answer == .quit)
        quit.hasQuestionOpen = true
        #expect(quit.answer == .showQuestion)
        #expect(QuitDuringDeletion(isDeleting: true, onlyScrubs: true).answer == .waitForDeletion)
    }

    @Test func quitAnywayDoesNotWaitButNeverClosesTryAgain() {
        var quit = QuitDuringDeletion(isDeleting: true, wasToldToQuitAnyway: true)
        #expect(quit.answer == .quit)
        quit.hasQuestionOpen = true
        #expect(quit.answer == .showQuestion)
    }
}
