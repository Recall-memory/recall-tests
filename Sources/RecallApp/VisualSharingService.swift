import Foundation
import RecallKit
import RecallServer

struct VisualSharingParts {
    let gate: any VisualGating
    let preview: VisualPreviewing
    let listener: any VisualListening
    var access: VisualAccessModel?
    var ranges: PictureRangeSource?
}

enum VisualSharingUnavailable: Error, Equatable, CustomStringConvertible {
    case notInThisBuild
    case stillOpening
    case unsigned
    case listenerFailed
    case notSaved

    var description: String {
        switch self {
        case .notInThisBuild:
            "This build can’t share screen images yet. Nothing is shared."
        case .stillOpening:
            "Recall’s data isn’t open. Nothing is shared."
        case .unsigned:
            "This copy of Recall isn’t signed, so it can’t check the AI app. Nothing is shared."
        case .listenerFailed:
            "Recall couldn’t open its connection for AI apps. Nothing is shared."
        case .notSaved:
            "Recall couldn’t save this setting. Nothing is shared."
        }
    }
}

enum VisualSharingState: Equatable {
    case off
    case on
    case unavailable(String)
}

@MainActor
final class VisualSharingService {
    typealias Make =
        @MainActor (
            _ isLocked: @escaping @Sendable () -> Bool,
            _ onEvent: @escaping @Sendable (VisualEvent) -> Void
        ) throws -> VisualSharingParts

    static let unbuilt: Make = { _, _ in throw VisualSharingUnavailable.notInThisBuild }

    static var limits: VisualLimits {
        var limits = VisualLimits()
        limits.regions = true
        limits.sharesOpenRange = true
        limits.requests = 20
        return limits
    }

    static func lockedOrGone(
        _ isLocked: @escaping @Sendable () -> Bool,
        dataDirectory: URL
    ) -> (@Sendable () -> Bool)? {
        guard let watch = DatabaseFileWatch(dataDirectory: dataDirectory) else { return nil }
        return { isLocked() || !watch.isStillThere() }
    }

    static func assembled(
        dataDirectory: URL,
        recall: URL,
        queries: @escaping @MainActor () -> RecallQueries?,
        origin: (any VisualOrigin)?,
        relayShipped: Bool,
        sessionsChanged: @escaping @Sendable () -> Void,
        endSession: @escaping (UUID) -> Void
    ) -> Make {
        { locked, onEvent in
            guard relayShipped, let origin else { throw VisualSharingUnavailable.notInThisBuild }
            guard let queries = queries(),
                let isLocked = lockedOrGone(locked, dataDirectory: dataDirectory)
            else { throw VisualSharingUnavailable.stillOpening }
            let policy: PeerPolicy
            do {
                policy = try PeerPolicy.recall()
            } catch {
                throw VisualSharingUnavailable.unsigned
            }
            let registrations = VisualRegistrations(dataDirectory: dataDirectory)
            let trust = VisualRegisteredTrust(
                relay: policy.identity.map {
                    VisualCodeIdentity(team: $0.team, identifier: $0.identifier)
                },
                registrations: registrations,
                ignoresGrants: true
            )
            let gate = VisualGate(
                trust: trust,
                origin: origin,
                locked: isLocked,
                limits: Self.limits,
                sessionsChanged: sessionsChanged,
                onEvent: Self.events(onEvent, changed: sessionsChanged)
            )
            let glue = VisualPeerGlue(
                gate: gate,
                serve: { MCPServer(queries: queries, visual: $0) },
                connected: { _ = registrations.recordConnection(registration: $0, at: Date()) },
                isLocked: isLocked,
                passes: { queries.visualPicturesPass($0, origin: origin) }
            )
            let listener: PeerListener
            do {
                listener = try PeerListener(
                    dataDirectory: dataDirectory,
                    policy: policy,
                    admit: { [glue] in glue.admit($0) }
                )
            } catch {
                throw VisualSharingUnavailable.listenerFailed
            }
            glue.attach(listener)
            return VisualSharingParts(
                gate: gate,
                preview: { await queries.visualPreview(frameID: $0, region: $1, origin: origin) },
                listener: glue,
                access: VisualAccessModel(
                    connections: { gate.sessions },
                    registrations: registrations,
                    recall: recall,
                    permissionChanged: { gate.permissionChanged(registration: $0) },
                    endSession: endSession,
                    lookupIssues: { gate.lookupIssues },
                    outcomes: { gate.outcomes },
                    checks: { gate.checkResults },
                    pending: { gate.awaitingReview },
                    sharesOpenRange: true,
                    closeRange: { kind in
                        guard let open = gate.openShare else { return }
                        let others = VisualClientKind.allCases.filter { $0 != kind }
                            .compactMap { (try? registrations.registration(for: $0))?.id }
                        guard !others.contains(open.share.registration) else { return }
                        gate.closeShare()
                        glue.closeSending()
                    }
                ),
                ranges: PictureRangeSource(
                    id: UUID(),
                    startedAt: Date(),
                    registration: { (try? registrations.registration(for: $0))?.id },
                    launchers: { registration in
                        Set(
                            gate.sessions.filter { $0.registration == registration }
                                .map(\.client.launcher)
                        )
                        .sorted { ($0.identifier, $0.team) < ($1.identifier, $1.team) }
                    },
                    choose: { since, until, display in
                        await Task.detached {
                            try? queries.visualShareChoice(
                                since: since,
                                until: until,
                                preferring: display,
                                origin: origin
                            )
                        }.value
                    },
                    savedEveryWindow: { since, until in
                        await Task.detached {
                            (try? queries.savedEveryWindow(since: since, until: until)) ?? false
                        }.value
                    },
                    open: { gate.open($0) },
                    close: {
                        gate.closeShare()
                        glue.closeSending()
                    },
                    status: { gate.openShare },
                    sent: { gate.sentPictures }
                )
            )
        }
    }

    nonisolated static func events(
        _ onEvent: @escaping @Sendable (VisualEvent) -> Void,
        changed: @escaping @Sendable () -> Void
    ) -> @Sendable (VisualEvent) -> Void {
        { event in
            onEvent(event)
            changed()
        }
    }

    private(set) var state = VisualSharingState.off

    var access: VisualAccessModel? { running?.parts.access }
    var ranges: PictureRangeSource? { running?.parts.ranges }
    private var running: (parts: VisualSharingParts, coordinator: VisualShareCoordinator)?
    private var draining: [any VisualListening] = []
    private let make: Make
    private let away: @Sendable () -> Bool
    private let present: @MainActor (ShareApprovalModel) -> Void
    private let dismiss: @MainActor () -> Void
    private let lockState = LockState()

    init(
        make: @escaping Make,
        away: @escaping @Sendable () -> Bool = { false },
        present: @escaping @MainActor (ShareApprovalModel) -> Void,
        dismiss: @escaping @MainActor () -> Void
    ) {
        self.make = make
        self.away = away
        self.present = present
        self.dismiss = dismiss
    }

    var hasActiveRequests: Bool {
        if running?.parts.listener.hasActiveRequests == true { return true }
        return draining.contains { $0.hasActiveRequests }
    }

    func apply(enabled: Bool) {
        guard enabled else {
            shutDown()
            state = .off
            return
        }
        guard running == nil else { return }
        do {
            let (stream, feed) = AsyncStream.makeStream(of: VisualEvent.self)
            let deliveries = VisualDeliveries()
            let parts = try make(
                { [lockState, away] in lockState.value || away() },
                {
                    deliveries.note($0)
                    feed.yield($0)
                }
            )
            let coordinator = VisualShareCoordinator(
                gate: parts.gate,
                preview: parts.preview,
                present: present,
                dismiss: dismiss,
                regionSheet: VisualShareCoordinator.part,
                deliveries: deliveries
            )
            coordinator.sessionChanged(locked: lockState.value)
            coordinator.start(stream)
            running = (parts, coordinator)
            state = .on
        } catch {
            state = .unavailable("\(error)")
        }
    }

    func switchTo(_ wanted: Bool, save: (Bool) throws -> Void) {
        if wanted {
            apply(enabled: true)
        } else {
            shutDown()
            state = .off
        }
        let running = wanted && state == .on
        guard running || !wanted else { return }
        do {
            try save(running)
        } catch {
            shutDown()
            state = .unavailable(VisualSharingUnavailable.notSaved.description)
        }
    }

    func sessionChanged(locked: Bool) {
        lockState.value = locked
        guard let running else { return }
        running.coordinator.sessionChanged(locked: locked)
        guard locked else { return }
        running.parts.listener.closeAll()
    }

    func endSession(_ session: UUID) {
        guard let running else { return }
        running.parts.gate.revoke(session: session)
        running.parts.listener.close(session: session)
    }

    func quit() {
        shutDown()
        state = .off
    }

    private func shutDown() {
        guard let running else { return }
        self.running = nil
        running.coordinator.stop()
        running.parts.listener.stop()
        draining = (draining + [running.parts.listener]).filter { $0.hasActiveRequests }
    }
}

private final class LockState: @unchecked Sendable {
    private let lock = NSLock()
    private var locked = false

    var value: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }
}
