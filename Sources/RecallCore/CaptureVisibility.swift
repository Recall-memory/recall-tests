public enum CaptureVisibility: Hashable, Sendable {
    case eligible
    case localOnly(windowIDs: Set<UInt32>)

    package static let noWindow: UInt32 = 0
    package static let everyWindow = CaptureVisibility.localOnly(windowIDs: [noWindow])

    public var isLocalOnly: Bool { self != .eligible }

    package var savesEveryWindow: Bool {
        guard case .localOnly(let windowIDs) = self else { return false }
        return windowIDs.contains(Self.noWindow)
    }

    public func merged(with other: CaptureVisibility) -> CaptureVisibility {
        switch (self, other) {
        case (.eligible, _): other
        case (_, .eligible): self
        case (.localOnly(let mine), .localOnly(let theirs)):
            .localOnly(windowIDs: mine.union(theirs))
        }
    }
}
