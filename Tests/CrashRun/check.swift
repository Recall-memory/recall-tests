public func crashCheck(_ history: RecallDatabase) throws -> String {
    try history.database.locked {
        var found: [String] = []
        for check in ["cipher_integrity_check", "integrity_check(3)"] {
            let statement = try history.database.prepare("PRAGMA \(check)")
            while try statement.step(), found.count < 4 {
                if let text = statement.string(at: 0), text != "ok" { found.append(text) }
            }
        }
        guard found.isEmpty else { return "DAMAGED " + found.joined(separator: " | ") }
        let rows = try history.database.prepare(
            "SELECT count(*) FROM moments WHERE bundle_id = 'test.example.writer'"
        )
        return "SOUND ROWS \(try rows.step() ? rows.int(at: 0) : -1)"
    }
}
