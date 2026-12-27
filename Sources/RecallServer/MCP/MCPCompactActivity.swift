import Foundation

enum MCPCompactActivity {
    static func text(_ masked: String) -> String {
        let lines = masked.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first, header.hasPrefix("Windows, "), lines.count > 1 else {
            return masked
        }
        var output = [String(header), "MM-DD then HHMM-HHMM. #N repeats the label defined by #N=."]
        var labels: [Data: Int] = [:]
        var day: Substring?
        let row =
            /([0-9]{2}-[0-9]{2}) ([0-9]{2}):([0-9]{2}) to ([0-9]{2}-[0-9]{2} )?([0-9]{2}):([0-9]{2}) (.+)/
        for line in lines.dropFirst() {
            guard
                let match = line.wholeMatch(of: row)
            else { return masked }
            let (_, date, startHour, startMinute, endDate, endHour, endMinute, label) =
                match.output
            if day != date {
                output.append(String(date))
                day = date
            }
            let end = endDate.map { " to \($0)" } ?? "-"
            let time = "\(startHour)\(startMinute)\(end)\(endHour)\(endMinute)"
            let key = Data(label.utf8)
            if let id = labels[key] {
                output.append("\(time) #\(id)")
            } else {
                let id = labels.count + 1
                labels[key] = id
                output.append("\(time) #\(id)=\(label)")
            }
        }
        let compact = output.joined(separator: "\n")
        return compact.utf8.count < masked.utf8.count ? compact : masked
    }
}
