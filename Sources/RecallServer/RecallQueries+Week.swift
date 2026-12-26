import Foundation
import RecallStorage

extension RecallQueries {
    static let weekDays = 7

    func weekReview(folders: String, now: Date, calendar: Calendar = .current) throws -> String {
        try underCurrentRules {
            try $0.builtWeekReview(folders: folders, now: now, calendar: calendar)
        }
    }

    private func builtWeekReview(folders: String, now: Date, calendar: Calendar) throws -> String {
        let today = calendar.startOfDay(for: now)
        let days = (0..<Self.weekDays).reversed().compactMap { back -> DateInterval? in
            guard let start = calendar.date(byAdding: .day, value: -back, to: today),
                let end = calendar.date(byAdding: .day, value: 1, to: start)
            else { return nil }
            return DateInterval(start: start, end: end)
        }
        guard let first = days.first, let last = days.last else {
            throw APIError.badRequest("Cannot work out the last seven days.")
        }
        return WeekReview.markdown(
            days: days,
            moments: try database.moments.moments(
                from: first.start,
                to: last.end,
                withText: false
            ),
            away: try database.moments.awayStretches(from: first.start, to: last.end),
            projects: WeekReview.projects(folders: folders),
            timeZone: calendar.timeZone
        )
    }
}
