import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let words = Array(CommandLine.arguments.dropFirst())
if words.count == 3, words[0] == "pictures" {
    Pictures.run(words[1], reads: Int(words[2]) ?? 300)
    exit(0)
}
if words.count == 3, words[0] == "plant" {
    try Check(work: URL(fileURLWithPath: words[1]), day: Day(start: Date(), scale: 1, profile: "")).plant(words[2])
    exit(0)
}
guard words.count == 7 || (words.count == 8 && words[0] == "check"), let port = Int(words[2]), let start = Double(words[3]),
    let minutes = Double(words[4]), let scale = Double(words[5])
else {
    print("usage: SoakRun run|client|check <work folder> <port> <start> <minutes> <scale> <profile>")
    exit(2)
}
let work = URL(fileURLWithPath: words[1])
let day = Day(start: Date(timeIntervalSince1970: start), scale: scale, profile: words[6])
let end = Date().addingTimeInterval(minutes * 60)
if words[0] == "client" {
    await Client.run(folder: work.appendingPathComponent("data"), port: port, day: day, until: end)
} else if words[0] == "check" {
    try await Check(work: work, day: day).run(last: ["last", "quick"].contains(words.last ?? ""), quick: words.last == "quick")
} else {
    let soak = try Soak(work: work, port: port, day: day, end: end, profile: words[6])
    try await soak.run()
}
