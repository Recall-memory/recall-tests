import CoreAudio
import Foundation

setbuf(stdout, nil)
let place = ProcessInfo.processInfo.environment
guard place["GITHUB_ACTIONS"] == "true", place["RUNNER_ENVIRONMENT"] == "github-hosted" else {
    print("Only for GitHub's Macs.")
    exit(3)
}
let system = AudioObjectID(kAudioObjectSystemObject)
let input = kAudioHardwarePropertyDefaultInputDevice
let output = kAudioHardwarePropertyDefaultOutputDevice
let prefix = "test.example.sound."
let printing = NSLock()

func say(_ line: String) {
    printing.lock()
    print(String(format: "%.3f", Date().timeIntervalSince1970), line)
    printing.unlock()
}

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}

func devices() -> [AudioObjectID] {
    var wanted = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &wanted, 0, nil, &size) == noErr, size >= 4 else { return [] }
    var found = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(system, &wanted, 0, nil, &size, &found) == noErr else { return [] }
    return Array(found.prefix(Int(size) / 4))
}

func uid(_ device: AudioObjectID) -> String {
    var wanted = address(kAudioDevicePropertyDeviceUID)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &wanted, 0, nil, &size, &value) == noErr else { return "none" }
    return value?.takeRetainedValue() as String? ?? "none"
}

func device(_ name: String) -> AudioObjectID? { devices().first { uid($0) == name } }

func chosen(_ selector: AudioObjectPropertySelector) -> String {
    var wanted = address(selector)
    var found = AudioObjectID(0), size: UInt32 = 4
    guard AudioObjectGetPropertyData(system, &wanted, 0, nil, &size, &found) == noErr, found != 0 else { return "none" }
    return uid(found)
}

func choose(_ selector: AudioObjectPropertySelector, _ name: String) -> String {
    guard var found = device(name) else { return "NO DEVICE \(name)" }
    var wanted = address(selector)
    let status = AudioObjectSetPropertyData(system, &wanted, 0, nil, 4, &found)
    return status == noErr ? "OK" : "FAILED \(status)"
}

func make(_ name: String, around part: String) -> String {
    let plan: [String: Any] = [
        kAudioAggregateDeviceUIDKey: prefix + name,
        kAudioAggregateDeviceNameKey: "Made-up \(name)",
        kAudioAggregateDeviceMainSubDeviceKey: part,
        kAudioAggregateDeviceIsPrivateKey: 0,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: part]],
    ]
    var made = AudioObjectID(0)
    let status = AudioHardwareCreateAggregateDevice(plan as CFDictionary, &made)
    return status == noErr ? "OK" : "FAILED \(status)"
}

func remove(_ name: String) -> String {
    guard let found = device(prefix + name) else { return "NO DEVICE \(name)" }
    let status = AudioHardwareDestroyAggregateDevice(found)
    return status == noErr ? "OK" : "FAILED \(status)"
}

func clear() {
    for one in devices().map(uid) where one.hasPrefix(prefix) { _ = remove(String(one.dropFirst(prefix.count))) }
}

clear()
Thread.detachNewThread {
    var last = ("", "")
    while true {
        let now = (chosen(input), chosen(output))
        if now.0 != last.0 { say("INPUT \(now.0)") }
        if now.1 != last.1 { say("OUTPUT \(now.1)") }
        last = now
        usleep(20_000)
    }
}
say("READY \(devices().map(uid).joined(separator: ","))")
while let line = readLine() {
    let words = line.split(separator: " ", maxSplits: 1).map(String.init)
    let more = words.count == 2 ? words[1].split(separator: " ", maxSplits: 1).map(String.init) : []
    var result = "NOT UNDERSTOOD"
    if more.count == 2, words[0] == "make" { result = make(more[0], around: more[1]) }
    if words.count == 2, words[0] == "remove" { result = remove(words[1]) }
    if words.count == 2, words[0] == "input" { result = choose(input, words[1]) }
    if words.count == 2, words[0] == "output" { result = choose(output, words[1]) }
    say("DONE \(line) | \(result)")
}
clear()
exit(0)
