import Foundation
import RecallCore

public struct FillTicket: Equatable, Sendable {
    public static let lifetime: Duration = .milliseconds(150)

    let issuer: UUID
    let change: Int
    let displayID: UInt32
    let filter: FilterInEffect
    let windows: [OnScreenWindow]
    let front: FrontWindowStamp
    let visibility: CaptureVisibility
    public let requestedAt: ContinuousClock.Instant
    var ownWindow: UUID?
    var sight = Sight.something

    func refusal(
        issuer: UUID,
        change: Int,
        displayID: UInt32,
        admitted: CaptureGate.Admitted,
        front: FrontWindowStamp,
        at now: ContinuousClock.Instant
    ) -> FrameDrop? {
        guard issuer == self.issuer, change == self.change, displayID == self.displayID,
            admitted.filter == filter, now - requestedAt <= Self.lifetime
        else { return .filterChanging }
        guard showsSameWindows(as: admitted) else { return .unjudgedWindow }
        guard self.front.isStill(front) else { return .frontChanged }
        return nil
    }

    private func showsSameWindows(as admitted: CaptureGate.Admitted) -> Bool {
        guard admitted.windows.count == windows.count else { return false }
        return zip(windows, admitted.windows).allSatisfy { before, now in
            if before == now { return true }
            var renamed = before
            renamed.title = now.title
            return renamed == now && admitted.ordinaryProcessIDs.contains(now.processID)
                && ChangingTitle.onlySpinsOrCounts(
                    now.title,
                    since: before.title,
                    inTerminal: admitted.terminalProcessIDs.contains(now.processID)
                )
        }
    }
}
