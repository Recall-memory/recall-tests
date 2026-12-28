import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    print("Only for GitHub's Macs. Nothing was asked to quit.")
    exit(3)
}
let args = CommandLine.arguments
guard args.count == 5, let pid = Int32(args[1]), let delay = Double(args[4]),
    let app = NSRunningApplication(processIdentifier: pid)
else {
    print("Usage: quitter PID LOG event|command DELAY, a negative delay asks once")
    exit(2)
}

func begun() -> Bool {
    guard let data = FileManager.default.contents(atPath: args[2]) else { return false }
    return String(decoding: data, as: UTF8.self).contains(" quit asked\n")
}
func now() -> Double { Date().timeIntervalSince1970 }

print("READY")
_ = readLine()
let first = now()
var reached = true
if args[3] == "event" { reached = app.terminate() }
let limit = first + 20
while !begun(), now() < limit { usleep(2_000) }
let seen = begun() ? now() : 0
var second = 0.0
var taken = false
if delay >= 0, seen > 0 {
    usleep(UInt32(delay * 1_000_000))
    second = now()
    taken = app.terminate()
}
print("ASKED \(first) \(reached) \(seen) \(second) \(taken)")
