import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let words = Array(CommandLine.arguments.dropFirst())
let verb = words.first ?? ""

guard ProcessInfo.processInfo.environment["PERF_CLOUD_MAC"] == "1" else {
    print("This opens windows, moves the pointer and records the screen. Only on a cloud Mac.")
    exit(3)
}

switch verb {
case "check":
    let checks = [Moves.check(), Samples.check(), PointingRun.check()]
    let good = checks.allSatisfy { $0 }
    say("pointcheck \(good ? "OK" : "WRONG \(checks)")")
    exit(good ? 0 : 4)
case "stage":
    guard words.count == 3, let kind = PageKind(rawValue: words[1]) else { exit(2) }
    Stage.run(kind: kind, go: words[2])
case "bare":
    Bare.run()
case "vault":
    Vault.run(helper: words.count > 1 ? words[1] : nil)
case "longstage":
    guard words.count == 2 else { exit(2) }
    LongStage.run(quiet: words[1])
case "long":
    guard words.count == 3, let minutes = Double(words[1]) else { exit(2) }
    let good = try await LongRun.run(minutes: minutes, quiet: words[2])
    exit(good ? 0 : 5)
case "ghost":
    Ghost.run()
case "ghosts":
    guard words.count >= 4, let atOnce = Int(words[2]) else { exit(2) }
    let started = try await Ghost.keepStarting(
        words[3],
        with: Array(words.dropFirst(4)),
        atOnce: atOnce,
        go: words[1]
    )
    say("ghosts started \(started) invisible browsers, \(atOnce) at once")
    exit(started == Ghost.launches.count * atOnce ? 0 : 5)
case "pointer":
    guard words.count == 3, let processID = Int32(words[1]) else { exit(2) }
    let moved = try await Pointer.drive(processID: processID, go: words[2])
    exit(moved ? 0 : 5)
case "point":
    guard words.count == 7, let kind = PageKind(rawValue: words[2]),
        let way = Way(rawValue: words[3]),
        let delay = Double(words[4])
    else { exit(2) }
    let worked = try await PointingRun.run(
        PointingPlan(
            label: words[1],
            kind: kind,
            way: way,
            delay: delay,
            go: words[5],
            bundleID: words[6]
        )
    )
    exit(worked ? 0 : 5)
default:
    print(
        "check | bare | stage <kind> <go> | ghosts <go> <at once> <program> <arguments> | pointer <process> <go> | point <label> <kind> <steady|plain|every> <delay> <go> <bundle>"
    )
    exit(2)
}
