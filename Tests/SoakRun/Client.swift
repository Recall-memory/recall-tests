import Foundation

enum Client {
    static func call(_ name: String, _ arguments: [String: Any]) -> Data {
        let body: [String: Any] = [
            "jsonrpc": "2.0", "id": Int.random(in: 1...1_000_000), "method": "tools/call",
            "params": ["name": name, "arguments": arguments],
        ]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    static func run(folder: URL, port: Int, day: Day, until end: Date) async {
        var random = Seeded(state: 99)
        var counts: [String: Int] = [:]
        var slowest = 0.0
        var took: [Double] = []
        var frame: Int?
        var said = Date()
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 60
        settings.httpMaximumConnectionsPerHost = 6
        let session = URLSession(configuration: settings)
        let base = "http://127.0.0.1:\(port)"
        while Date() < end {
            let at = day.now()
            let wait: Double
            switch at.phase {
            case .busy, .meeting: wait = 45
            case .quiet, .paused, .locked: wait = 150
            case .asleep: wait = 60
            }
            let word = ScreenMaker.words[Int(random.next() % UInt64(ScreenMaker.words.count))]
            var requests: [(String, URLRequest)] = []
            func get(_ kind: String, _ path: String) {
                requests.append((kind, URLRequest(url: URL(string: base + path)!)))
            }
            func post(_ kind: String, _ body: Data) {
                var request = URLRequest(url: URL(string: base + "/mcp")!)
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                requests.append((kind, request))
            }
            get("health", "/v1/health")
            post("list", try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]))
            post("search", call("search", ["q": word]))
            post("evidence", call("search", ["q": "\(word) budget review", "format": "evidence"]))
            post("activity", call("get_recent_activity", ["since": "30m"]))
            get("web-search", "/v1/search?q=\(word)&limit=20")
            get("timeline", "/v1/timeline?since=30m")
            get("frames", "/v1/frames?since=30m&limit=50")
            if let frame { get("frame", "/v1/frame?id=\(frame)") }
            let token = (try? String(contentsOf: folder.appendingPathComponent("server-token"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let picked = requests.filter { _ in random.next() % 3 != 0 }
            let leaveEarly = random.next() % 12 == 0
            for group in stride(from: 0, to: picked.count, by: 3).map({ Array(picked[$0..<min($0 + 3, picked.count)]) }) {
                await withTaskGroup(of: (String, String, Double, Data?).self) { tasks in
                    for (kind, plain) in group {
                        var request = plain
                        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                        let ready = request
                        tasks.addTask {
                            let begin = Date()
                            if leaveEarly {
                                let task = Task { _ = try? await session.data(for: ready) }
                                try? await Task.sleep(for: .milliseconds(15))
                                task.cancel()
                                return (kind, "left", 0, nil)
                            }
                            do {
                                let (data, response) = try await session.data(for: ready)
                                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                                let failed = String(data: data.prefix(4_000), encoding: .utf8)?.contains("\"isError\":true") == true
                                return (kind, code == 200 && !failed ? "ok" : "bad\(code)", Date().timeIntervalSince(begin), data)
                            } catch {
                                return (kind, "failed\((error as NSError).code)", Date().timeIntervalSince(begin), nil)
                            }
                        }
                    }
                    for await (kind, result, seconds, data) in tasks {
                        let place = at.phase == .asleep ? "asleep." : ""
                        counts[place + (result == "ok" ? "ok" : "\(kind).\(result)"), default: 0] += 1
                        if result == "ok" {
                            took.append(seconds)
                            slowest = max(slowest, seconds)
                        }
                        if kind == "frames", let data,
                            let found = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                            let list = found["frames"] as? [[String: Any]], !list.isEmpty {
                            frame = list[Int(random.next() % UInt64(list.count))]["id"] as? Int
                        }
                    }
                }
            }
            if Date().timeIntervalSince(said) > 600 / day.scale {
                said = Date()
                let sorted = took.sorted()
                let line = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                say("C \(Int(Date().timeIntervalSince(day.start) / 60)) mid_ms=\(f((sorted.isEmpty ? 0 : sorted[sorted.count / 2]) * 1_000, 0)) slow_ms=\(f(slowest * 1_000, 0)) \(line)")
                took = []
                slowest = 0
            }
            try? await Task.sleep(for: .seconds(wait / day.scale))
        }
        say("C END " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    }
}
