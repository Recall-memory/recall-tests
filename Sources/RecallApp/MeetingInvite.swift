import EventKit
import Foundation

nonisolated struct MeetingInvite: Equatable, Sendable {
    let title: String?
    let invited: [String]
}

nonisolated struct MeetingInviteEvent: Sendable {
    struct Attendee: Sendable {
        let name: String?
        var currentUser = false
        var declined = false
        var person = true
    }

    let start: Date
    let end: Date
    let url: URL?
    let title: String?
    var allDay = false
    var canceled = false
    var attendees: [Attendee] = []

    private func matches(_ app: MeetingApp) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
            parts.port == nil || parts.port == 443,
            let host = parts.percentEncodedHost?.lowercased(),
            host.range(of: #"^[a-z0-9]+([.-][a-z0-9]+)*$"#, options: .regularExpression) != nil
        else { return false }
        switch app {
        case .teams:
            return host == "teams.microsoft.com" || host == "teams.live.com"
        case .zoom:
            return host == "zoom.us" || host.hasSuffix(".zoom.us")
        case .webex:
            return host == "webex.com" || host.hasSuffix(".webex.com")
        case .meet:
            return host == "meet.google.com"
        case .other:
            return MeetingApp.allCases.contains(where: matches)
        }
    }

    static func match(
        _ events: [Self],
        app: MeetingApp,
        start: Date,
        end: Date
    ) -> MeetingInvite? {
        let candidates = events.filter { event in
            !event.allDay && !event.canceled && event.start < event.end
                && event.start < end && start < event.end && event.matches(app)
                && !event.attendees.contains { $0.currentUser && $0.declined }
        }
        guard candidates.count == 1, let event = candidates.first else { return nil }
        var seen = Set<String>()
        let names = event.attendees.compactMap { attendee -> String? in
            guard attendee.person, !attendee.currentUser, !attendee.declined,
                let name = displayText(attendee.name, isTitle: false),
                seen.insert(name.lowercased()).inserted
            else { return nil }
            return name
        }
        let title = displayText(event.title, isTitle: true)
        guard title != nil || !names.isEmpty else { return nil }
        return MeetingInvite(title: title, invited: names)
    }

    private static func displayText(_ raw: String?, isTitle: Bool) -> String? {
        guard let raw, raw.utf8.count <= (isTitle ? 256 : 128),
            raw.unicodeScalars.allSatisfy({ scalar in
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter,
                    .modifierLetter, .nonspacingMark, .spacingMark:
                    true
                case .decimalNumber:
                    isTitle
                default:
                    " '-’".unicodeScalars.contains(scalar)
                        || (isTitle && ",&()".unicodeScalars.contains(scalar))
                }
            }), raw.contains(where: { $0.isLetter })
        else { return nil }
        return raw.split(separator: " ").joined(separator: " ")
    }
}

nonisolated struct MeetingInviteReader: Sendable {
    private let hasAccess: @Sendable () -> Bool
    private let request: @Sendable () async -> Bool
    private let events: @Sendable (Date, Date) -> [MeetingInviteEvent]

    init() {
        hasAccess = { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
        request = {
            guard !Task.isCancelled, Bundle.main.bundleURL.pathExtension == "app",
                Bundle.main.infoDictionary?["RecallVerificationOnly"] == nil,
                Bundle.main.infoDictionary?["NSCalendarsFullAccessUsageDescription"] is String,
                ProcessInfo.processInfo.environment["RECALL_TEST_HOOKS"] != "1",
                EKEventStore.authorizationStatus(for: .event) == .notDetermined
            else { return false }
            return (try? await EKEventStore().requestFullAccessToEvents()) == true
        }
        events = { start, end in
            let store = EKEventStore()
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            let matches = store.events(matching: predicate)
            guard !Task.isCancelled, matches.count <= 256 else { return [] }
            guard matches.allSatisfy({ !Task.isCancelled && ($0.attendees?.count ?? 0) <= 256 })
            else { return [] }
            return matches.compactMap { event in
                guard !Task.isCancelled, let from = event.startDate, let to = event.endDate else {
                    return nil
                }
                return MeetingInviteEvent(
                    start: from,
                    end: to,
                    url: event.url,
                    title: event.title,
                    allDay: event.isAllDay,
                    canceled: event.status == .canceled,
                    attendees: (event.attendees ?? []).map {
                        .init(
                            name: $0.name,
                            currentUser: $0.isCurrentUser,
                            declined: $0.participantStatus == .declined,
                            person: $0.participantType == .person
                        )
                    }
                )
            }
        }
    }

    init(
        hasAccess: @escaping @Sendable () -> Bool,
        request: @escaping @Sendable () async -> Bool = { false },
        events: @escaping @Sendable (Date, Date) -> [MeetingInviteEvent]
    ) {
        self.hasAccess = hasAccess
        self.request = request
        self.events = events
    }

    var authorized: Bool { hasAccess() }

    func authorizeFromButton() async -> Bool {
        guard !Task.isCancelled else { return false }
        if hasAccess() { return true }
        guard await request(), !Task.isCancelled else { return false }
        return hasAccess()
    }

    @concurrent
    func match(app: MeetingApp, start: Date, end: Date) async -> MeetingInvite? {
        guard MeetingNotesRange(start: start, end: end) != nil,
            end.timeIntervalSince(start) <= 86_400, !Task.isCancelled, hasAccess()
        else { return nil }
        let candidates = events(start, end)
        guard !Task.isCancelled, hasAccess() else { return nil }
        let result = MeetingInviteEvent.match(candidates, app: app, start: start, end: end)
        return !Task.isCancelled && hasAccess() ? result : nil
    }
}
