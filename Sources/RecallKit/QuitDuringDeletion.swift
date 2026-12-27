package struct QuitDuringDeletion: Equatable, Sendable {
    package enum Answer: Equatable, Sendable {
        case quit
        case showQuestion
        case goOnDeleting
        case keepWaiting
        case waitForDeletion
    }

    package var isDeleting = false
    package var onlyScrubs = false
    package var isWaiting = false
    package var hasQuestionOpen = false
    package var asksToQuitAnyway = false
    package var wasToldToQuitAnyway = false
    package var isLogoutOrShutdown = false

    package init(
        isDeleting: Bool = false,
        onlyScrubs: Bool = false,
        isWaiting: Bool = false,
        hasQuestionOpen: Bool = false,
        asksToQuitAnyway: Bool = false,
        wasToldToQuitAnyway: Bool = false,
        isLogoutOrShutdown: Bool = false
    ) {
        self.isDeleting = isDeleting
        self.onlyScrubs = onlyScrubs
        self.isWaiting = isWaiting
        self.hasQuestionOpen = hasQuestionOpen
        self.asksToQuitAnyway = asksToQuitAnyway
        self.wasToldToQuitAnyway = wasToldToQuitAnyway
        self.isLogoutOrShutdown = isLogoutOrShutdown
    }

    package var answer: Answer {
        if hasQuestionOpen { return .showQuestion }
        guard isDeleting || isWaiting, !wasToldToQuitAnyway else { return .quit }
        if isLogoutOrShutdown { return onlyScrubs ? .quit : .goOnDeleting }
        return isWaiting || asksToQuitAnyway ? .keepWaiting : .waitForDeletion
    }
}
