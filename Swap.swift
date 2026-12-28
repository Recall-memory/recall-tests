import AppKit
import Darwin

setlinebuf(stdout)

let arguments = CommandLine.arguments
let places = URL(fileURLWithPath: "/Applications")
let files = FileManager.default
let cases = [
    1: "moved aside, new one in its place, old one deleted",
    2: "swapped in one step, old one deleted",
    3: "deleted, new one copied in",
    4: "deleted, nothing new",
    5: "nothing changed",
]

func place(_ number: Int) -> URL { places.appendingPathComponent("Swap-\(number).app") }

func identifier(_ number: Int) -> String { "test.swap.number\(number)" }

func plist(_ app: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    else { return nil }
    return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
}

func version(_ app: URL) -> String {
    plist(app)?["CFBundleShortVersionString"] as? String ?? "can't be read"
}

func path(of pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    errno = 0
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    let code = errno
    guard length > 0 else { return "none, error \(code) (\(String(cString: strerror(code))))" }
    return String(cString: buffer)
}

func describe(_ app: NSRunningApplication?) -> String {
    guard let app else { return "macOS doesn't know the app" }
    let url = app.bundleURL
    let there = url.map { "Info.plist there: \(version($0))" } ?? "no place to read"
    return [
        "bundleURL: \(url?.path ?? "none")",
        "bundleIdentifier: \(app.bundleIdentifier ?? "none")",
        there,
        "isTerminated: \(app.isTerminated)",
    ].joined(separator: " | ")
}

func run(_ tool: String, _ words: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = words
    process.standardOutput = pipe
    try process.run()
    let said = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw CocoaError(
            .executableLoad,
            userInfo: [NSLocalizedDescriptionKey: "\(tool) ended with \(process.terminationStatus)"]
        )
    }
    return String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func build(_ app: URL, number: Int, version: String) throws {
    let contents = app.appendingPathComponent("Contents")
    let programs = contents.appendingPathComponent("MacOS")
    try files.createDirectory(at: programs, withIntermediateDirectories: true)
    let values: [String: Any] = [
        "CFBundleExecutable": "Swap",
        "CFBundleIdentifier": identifier(number),
        "CFBundleName": "Swap \(number)",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
        "LSUIElement": true,
    ]
    try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        .write(to: contents.appendingPathComponent("Info.plist"))
    try files.copyItem(
        at: URL(fileURLWithPath: arguments[0]),
        to: programs.appendingPathComponent("Swap")
    )
    _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
}

func rename(_ from: URL, _ to: URL, swap: Bool = false) throws {
    guard renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

func test() throws -> [String] {
    let work = URL(fileURLWithPath: arguments[2]).appendingPathComponent("replaced-apps")
    try files.createDirectory(at: work, withIntermediateDirectories: false)
    let system = ProcessInfo.processInfo.operatingSystemVersion
    let name = "macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
    var pids: [Int: pid_t] = [:]
    var held: [Int: NSRunningApplication] = [:]
    var broken: [String] = []

    func look(_ number: Int, _ moment: String) throws {
        let pid = pids[number]!
        let lead = "\(name) | \(number), \(cases[number]!) | \(moment)"
        let runs = kill(pid, 0) == 0
        let fresh = try run(arguments[0], ["look", "\(pid)"])
        print("\(lead) | new process | runs: \(runs) | \(fresh) | place now: \(version(place(number)))")
        print("\(lead) | same process | \(describe(held[number]))")
        if !runs { broken.append("\(number) ended by itself, \(moment)") }
        if number == 5 || moment == "before" {
            let expected = place(number).appendingPathComponent("Contents/MacOS/Swap").path
            if path(of: pid) != expected || held[number]?.bundleURL?.path != place(number).path
                || version(place(number)) != "1"
            {
                broken.append("\(number) isn't as expected, \(moment)")
            }
        }
    }

    defer { pids.values.forEach { _ = kill($0, SIGTERM) } }
    for number in cases.keys.sorted() {
        try build(place(number), number: number, version: "1")
        try build(work.appendingPathComponent("New-\(number).app"), number: number, version: "2")
        let note = work.appendingPathComponent("pid-\(number)")
        _ = try run("/usr/bin/open", ["-g", "-n", place(number).path, "--args", "stay", note.path])
        let end = Date(timeIntervalSinceNow: 60)
        while pids[number] == nil, Date() < end {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            pids[number] = (try? String(contentsOf: note, encoding: .utf8)).flatMap { pid_t($0) }
        }
        guard let pid = pids[number] else { return ["\(number) didn't start"] }
        held[number] = NSRunningApplication(processIdentifier: pid)
        try look(number, "before")
    }

    var changed: [Int: Date] = [:]
    for number in cases.keys.sorted() {
        let (app, new) = (place(number), work.appendingPathComponent("New-\(number).app"))
        let old = work.appendingPathComponent("Old-\(number).app")
        do {
            switch number {
            case 1:
                try rename(app, old)
                try look(number, "moved aside, nothing in its place yet")
                try rename(new, app)
                try look(number, "new one there, old one not deleted yet")
                try files.removeItem(at: old)
            case 2:
                try rename(new, app, swap: true)
                try look(number, "swapped, old one not deleted yet")
                try files.removeItem(at: new)
            case 3:
                try files.removeItem(at: app)
                try look(number, "deleted, nothing in its place yet")
                try files.copyItem(at: new, to: app)
            case 4:
                try files.removeItem(at: app)
            default:
                break
            }
        } catch {
            broken.append("\(number) couldn't be changed: \(error)")
        }
        changed[number] = Date()
        try look(number, "right after")
    }
    for minutes in [1, 5] {
        for number in cases.keys.sorted() {
            RunLoop.main.run(until: changed[number]!.addingTimeInterval(Double(minutes) * 60))
            try look(number, "after \(minutes) min")
        }
    }
    for number in 1...3 where version(place(number)) != "2" {
        broken.append("the new one of \(number) isn't there")
    }
    return broken
}

switch arguments.dropFirst().first {
case "stay":
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    try "\(getpid())".write(toFile: arguments[2], atomically: true, encoding: .utf8)
    DispatchQueue.main.asyncAfter(deadline: .now() + 900) { exit(0) }
    app.run()
case "look":
    let pid = pid_t(arguments[2])!
    print("proc_pidpath: \(path(of: pid)) | \(describe(NSRunningApplication(processIdentifier: pid)))")
case "test":
    var isVirtual: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard ProcessInfo.processInfo.environment["CLOUD_JOB"] == "1",
        sysctlbyname("kern.hv_vmm_present", &isVirtual, &size, nil, 0) == 0, isVirtual == 1
    else {
        print("only on a cloud Mac")
        exit(2)
    }
    let broken = try test()
    print(broken.isEmpty ? "TEST WORKED" : "TEST BROKEN: " + broken.joined(separator: "; "))
    exit(broken.isEmpty ? 0 : 1)
default:
    exit(2)
}
