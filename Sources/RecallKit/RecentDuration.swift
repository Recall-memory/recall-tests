public enum RecentDuration {
    public static let minutesPerDay = 24 * 60
    public static let maximumMinutes = 7 * minutesPerDay
    public static let menuChoices = [5, 15, 60, minutesPerDay]

    public static func minutes(from text: String) -> Int? {
        let number = text.dropLast()
        guard let unit = text.last, number.allSatisfy({ "0123456789".contains($0) }),
            let amount = Int(number), amount > 0
        else {
            return nil
        }
        let minutes: Int
        switch unit {
        case "m": minutes = amount
        case "h":
            guard amount <= maximumMinutes / 60 else { return nil }
            minutes = amount * 60
        case "d":
            guard amount <= maximumMinutes / minutesPerDay else { return nil }
            minutes = amount * minutesPerDay
        default: return nil
        }
        return minutes <= maximumMinutes ? minutes : nil
    }

    public static func phrase(minutes: Int) -> String {
        if minutes > 0, minutes % minutesPerDay == 0 {
            let days = minutes / minutesPerDay
            return days == 1 ? "day" : "\(days) days"
        }
        return minutes == 1 ? "minute" : "\(minutes) minutes"
    }
}
