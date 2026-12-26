package struct QuitLimit: Equatable, Sendable {
    package static let longest: Duration = .seconds(20)

    private let start: ContinuousClock.Instant

    package init(from start: ContinuousClock.Instant = .now) { self.start = start }

    package func left(
        atMost most: Duration = longest,
        now: ContinuousClock.Instant = .now
    ) -> Duration {
        max(.zero, min(most, Self.longest - start.duration(to: now)))
    }
}
