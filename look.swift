import Darwin
import Foundation

let me = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let key = "value"
setvbuf(stdout, nil, _IOLBF, 0)
var held: Int32 = -1

func fail(_ text: String) -> Never {
    print("STOPPED: \(text)")
    exit(2)
}

func child(_ arguments: [String], tool: URL = me) -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = tool
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return "could not start: \(error)" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func service() -> String {
    let tool = URL(fileURLWithPath: "/usr/bin/pgrep")
    let found = child(["-U", "\(getuid())", "-x", "cfprefsd"], tool: tool)
    return found.isEmpty ? "none" : found.replacingOccurrences(of: "\n", with: " ")
}

func change(_ suite: String, to value: String?) -> String {
    guard let defaults = UserDefaults(suiteName: suite) else { return "no defaults" }
    if let value {
        defaults.set(value, forKey: key)
    } else {
        defaults.removeObject(forKey: key)
    }
    let said = defaults.synchronize()
    return "synchronize said \(said), same process reads \(defaults.string(forKey: key) ?? "nothing")"
}

func onDisk(_ suite: String) -> String {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/\(suite).plist")
    guard let data = try? Data(contentsOf: url) else { return "no file" }
    guard
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
            as? [String: Any]
    else { return "unreadable file, \(data.count) bytes" }
    return plist[key] as? String ?? "nothing"
}

func writes(_ bytes: Int, at url: URL) -> Int32 {
    let file = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard file >= 0 else { return errno }
    defer { close(file) }
    let data = [UInt8](repeating: 7, count: bytes)
    guard write(file, data, bytes) == bytes else { return errno }
    return fsync(file) == 0 ? 0 : errno
}

func isFull(_ folder: URL) -> Bool {
    let url = folder.appendingPathComponent("try")
    defer { unlink(url.path) }
    return writes(4096, at: url) == ENOSPC
}

func fill(_ folder: URL) -> Bool {
    let big = open(folder.appendingPathComponent("big").path, O_WRONLY | O_CREAT, 0o600)
    guard big >= 0 else { return false }
    var size: Int64 = 8 << 30
    while size >= 4096 {
        var ask = fstore_t(
            fst_flags: UInt32(F_ALLOCATEALL),
            fst_posmode: F_PEOFPOSMODE,
            fst_offset: 0,
            fst_length: size,
            fst_bytesalloc: 0
        )
        guard fcntl(big, F_PREALLOCATE, &ask) == 0 else {
            size /= 2
            continue
        }
        if ask.fst_bytesalloc <= 0 { break }
    }
    fsync(big)
    held = big
    for number in 0..<20_000 {
        if writes(4096, at: folder.appendingPathComponent("small-\(number)")) == ENOSPC { break }
    }
    return isFull(folder)
}

func release() {
    if held >= 0 { close(held) }
    held = -1
}

func answer(_ result: Int32) -> String {
    result == 0 ? "worked" : String(cString: strerror(errno))
}

func round(_ number: Int, full: Bool, new: String?, signal: String, home: URL) {
    let suite = "example.look.\(UUID().uuidString)"
    let folder = home.appendingPathComponent("look-\(UUID().uuidString)")
    let kept = home.appendingPathComponent("kept-\(UUID().uuidString)")
    let plist = home.appendingPathComponent("Library/Preferences/\(suite).plist")
    let manager = FileManager.default
    defer {
        release()
        try? manager.removeItem(at: folder)
        try? manager.removeItem(at: kept)
        try? manager.removeItem(at: plist)
    }
    do {
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.createDirectory(at: kept, withIntermediateDirectories: false)
    } catch { return print("round \(number): no folder, \(error)") }
    let removed = kept.appendingPathComponent("removed")
    let emptied = kept.appendingPathComponent("emptied")
    guard writes(100, at: removed) == 0, writes(100, at: emptied) == 0 else {
        return print("round \(number): no files")
    }
    var lines = ["round \(number): full \(full), old to \(new ?? "removed"), signal \(signal)"]
    lines.append("  start: " + child(["change", suite, "old"]))
    for _ in 0..<50 where onDisk(suite) != "old" { usleep(200_000) }
    let started = onDisk(suite) == "old"
    lines.append("  start, file has: " + onDisk(suite))
    if full {
        guard fill(folder) else {
            return print("round \(number): the disk did not get full, does not count")
        }
    }
    lines.append("  change: " + child(["change", suite] + (new.map { [$0] } ?? [])))
    lines.append("  new process reads: " + child(["read", suite]))
    lines.append("  file has: " + onDisk(suite))
    let before = !full || isFull(folder)
    let first = service()
    _ = child(["-" + signal, "cfprefsd"], tool: URL(fileURLWithPath: "/usr/bin/killall"))
    sleep(2)
    lines.append("  after the restart, new process reads: " + child(["read", suite]))
    lines.append("  after the restart, file has: " + onDisk(suite))
    let second = service()
    let after = !full || isFull(folder)
    lines.append("  remove a file: " + answer(unlink(removed.path)))
    let file = open(emptied.path, O_WRONLY)
    if file >= 0 {
        lines.append("  empty a file: " + answer(ftruncate(file, 0)))
        lines.append("  and sync it: " + answer(fsync(file)))
        close(file)
    } else {
        lines.append("  open the file to empty: " + answer(file))
    }
    release()
    try? manager.removeItem(at: folder)
    sleep(2)
    lines.append("  with space again, new process reads: " + child(["read", suite]))
    lines.append("  with space again, file has: " + onDisk(suite))
    if full { lines.append("  still full before the restart: \(before), after it: \(after)") }
    lines.append("  service before: \(first), after: \(second)")
    let counts = started && before && after && first != "none" && first != second
    lines.append(counts ? "  counts" : "  DOES NOT COUNT")
    lines.forEach { print($0) }
}

let home = FileManager.default.homeDirectoryForCurrentUser
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
    ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
    home.path == "/Users/runner"
else { fail("this only runs on a GitHub Mac") }

let arguments = CommandLine.arguments
switch arguments.count > 1 ? arguments[1] : "" {
case "change" where arguments.count > 2:
    print(change(arguments[2], to: arguments.count > 3 ? arguments[3] : nil))
case "read" where arguments.count > 2:
    print(UserDefaults(suiteName: arguments[2])?.string(forKey: key) ?? "nothing")
case "look":
    print(ProcessInfo.processInfo.operatingSystemVersionString)
    var number = 0
    for full in [false, true] {
        for new in [nil, "new"] as [String?] {
            for signal in ["TERM", "KILL"] {
                for _ in 0..<(full ? 3 : 1) {
                    number += 1
                    round(number, full: full, new: new, signal: signal, home: home)
                }
            }
        }
    }
default:
    fail("unknown command")
}
