import CoreAudio
import Foundation
import os

setbuf(stdout, nil)
let place = ProcessInfo.processInfo.environment
guard place["GITHUB_ACTIONS"] == "true", place["RUNNER_ENVIRONMENT"] == "github-hosted" else {
    print("Only for GitHub's Macs.")
    exit(3)
}
let words = CommandLine.arguments
let system = AudioObjectID(kAudioObjectSystemObject)
let rate = 48_000.0

func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func devices() -> [AudioObjectID] {
    var wanted = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &wanted, 0, nil, &size) == noErr, size >= 4 else { return [] }
    var found = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    return AudioObjectGetPropertyData(system, &wanted, 0, nil, &size, &found) == noErr ? found : []
}

func text(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var wanted = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &wanted, 0, nil, &size, &value) == noErr else { return "unreadable" }
    return value?.takeRetainedValue() as String? ?? "none"
}

func streams(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var wanted = address(kAudioDevicePropertyStreams, scope)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(device, &wanted, 0, nil, &size) == noErr ? Int(size) / 4 : 0
}

func chosen(_ selector: AudioObjectPropertySelector) -> AudioObjectID {
    var wanted = address(selector)
    var device = AudioObjectID(0), size: UInt32 = 4
    return AudioObjectGetPropertyData(system, &wanted, 0, nil, &size, &device) == noErr ? device : 0
}

func choose(_ selector: AudioObjectPropertySelector, _ device: AudioObjectID) -> OSStatus {
    var wanted = address(selector), device = device
    return AudioObjectSetPropertyData(system, &wanted, 0, nil, 4, &device)
}

func nominalRate(_ device: AudioObjectID) -> Double {
    var wanted = address(kAudioDevicePropertyNominalSampleRate)
    var value = 0.0, size: UInt32 = 8
    return AudioObjectGetPropertyData(device, &wanted, 0, nil, &size, &value) == noErr ? value : 0
}

func driver() -> AudioObjectID {
    guard words.count > 2,
        let found = devices().first(where: { text($0, kAudioDevicePropertyDeviceUID) == words[2] })
    else {
        print("NO DEVICE")
        exit(4)
    }
    return found
}

func use(_ reader: AudioDeviceIOProcID, on device: AudioObjectID, notThe scope: AudioObjectPropertyScope) {
    let count = streams(device, scope)
    guard count > 0 else { return }
    let length = 12 + 4 * count
    let usage = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 8)
    defer { usage.deallocate() }
    usage.initializeMemory(as: UInt8.self, repeating: 0, count: length)
    usage.storeBytes(of: unsafeBitCast(reader, to: UInt.self), as: UInt.self)
    usage.storeBytes(of: UInt32(count), toByteOffset: 8, as: UInt32.self)
    var wanted = address(kAudioDevicePropertyIOProcStreamUsage, scope)
    let status = AudioObjectSetPropertyData(device, &wanted, 0, nil, UInt32(length), usage)
    if status != noErr { print("STREAMS STILL ON \(status)") }
}

func floats(_ file: String) -> [Float]? {
    guard let data = FileManager.default.contents(atPath: file), data.count >= 4 else { return nil }
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

func hostSeconds(_ ticks: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(ticks)) / 1e9 }

func unixTime(ofHost seconds: Double) -> Double {
    Date().timeIntervalSince1970 + seconds - hostSeconds(mach_absolute_time())
}

struct Playing {
    var samples: [Float] = []
    var startsAt = 0.0
    var firstSample: Double?
    var position = 0
    var isOn = false
    var noise: [Float] = []
    var noisePosition = 0
    var nextSample = -1.0
    var lost = 0.0
}

func play(on device: AudioObjectID, noise: [Float]) {
    let playing = OSAllocatedUnfairLock(uncheckedState: Playing(noise: noise))
    let missed = OSAllocatedUnfairLock(initialState: 0)
    var reader: AudioDeviceIOProcID?
    let made = AudioDeviceCreateIOProcIDWithBlock(&reader, device, nil) { _, _, _, output, time in
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        let done: Void? = playing.withLockIfAvailableUnchecked { state in
            guard let first = buffers.first, let data = first.mData else { return }
            let channels = Int(max(first.mNumberChannels, 1))
            let frames = Int(first.mDataByteSize) / 4 / channels
            let out = data.assumingMemoryBound(to: Float.self)
            let sample = time.pointee.mSampleTime
            if state.isOn, state.nextSample >= 0, abs(sample - state.nextSample) > 1 {
                state.lost += abs(sample - state.nextSample) / rate
            }
            state.nextSample = sample + Double(frames)
            let now = hostSeconds(time.pointee.mHostTime)
            if state.isOn {
                let first = state.firstSample ?? sample + (state.startsAt - now) * rate
                state.firstSample = first
                state.position = Int((sample - first).rounded())
            }
            for frame in 0..<frames {
                var value: Float = 0
                if !state.noise.isEmpty {
                    value = state.noise[state.noisePosition]
                    state.noisePosition = (state.noisePosition + 1) % state.noise.count
                }
                if state.isOn {
                    let at = state.position + frame
                    if at >= 0, at < state.samples.count { value += state.samples[at] }
                }
                for channel in 0..<channels { out[frame * channels + channel] = value }
            }
            if state.isOn { state.position += frames }
        }
        if done == nil { missed.withLock { $0 += 1 } }
    }
    guard made == noErr, let reader else {
        print("NO PLAYER \(made)")
        exit(5)
    }
    use(reader, on: device, notThe: kAudioObjectPropertyScopeInput)
    let status = AudioDeviceStart(device, reader)
    guard status == noErr else {
        print("NOT STARTED \(status)")
        exit(5)
    }
    print("PLAYER READY")
    while let line = readLine() {
        let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
        guard parts.count == 4, parts[0] == "play", let start = Double(parts[2]), let samples = floats(parts[3]) else {
            print("NOT UNDERSTOOD")
            continue
        }
        let name = parts[1]
        let wait = start - Date().timeIntervalSince1970
        guard wait > 0.05 else {
            print("TOO LATE \(name) \(wait)")
            continue
        }
        guard chosen(kAudioHardwarePropertyDefaultInputDevice) == device else {
            print("NOT THE MICROPHONE \(name)")
            continue
        }
        let host = hostSeconds(mach_absolute_time()) + wait
        missed.withLock { $0 = 0 }
        playing.withLockUnchecked { state in
            state.samples = samples
            state.startsAt = host
            state.firstSample = nil
            state.position = -Int(wait * rate)
            state.lost = 0
            state.isOn = true
        }
        let began = unixTime(ofHost: host)
        print("BEGINS \(name) \(String(format: "%.3f", began))")
        let limit = Date().addingTimeInterval(wait + Double(samples.count) / rate + 10)
        while playing.withLockUnchecked({ $0.position < samples.count }), Date() < limit { usleep(20_000) }
        let (position, lost) = playing.withLockUnchecked { state in
            defer { state.isOn = false }
            return (state.position, state.lost)
        }
        let blocks = missed.withLock { $0 }
        let word = position >= samples.count ? "ENDED" : "STUCK"
        print("\(word) \(name) \(String(format: "%.3f", lost)) \(blocks)")
    }
    AudioDeviceStop(device, reader)
    AudioDeviceDestroyIOProcID(device, reader)
    exit(0)
}

func listen(on device: AudioObjectID, for seconds: Double) {
    let peak = OSAllocatedUnfairLock(initialState: Float(0))
    var reader: AudioDeviceIOProcID?
    let made = AudioDeviceCreateIOProcIDWithBlock(&reader, device, nil) { _, input, _, _, _ in
        var loudest: Float = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let data = buffer.mData else { continue }
            let values = UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: Float.self),
                count: Int(buffer.mDataByteSize) / 4
            )
            for value in values { loudest = max(loudest, abs(value)) }
        }
        let found = loudest
        peak.withLock { $0 = max($0, found) }
    }
    guard made == noErr, let reader else {
        print("NO LISTENER \(made)")
        exit(5)
    }
    use(reader, on: device, notThe: kAudioObjectPropertyScopeOutput)
    let status = AudioDeviceStart(device, reader)
    usleep(UInt32(seconds * 1_000_000))
    AudioDeviceStop(device, reader)
    AudioDeviceDestroyIOProcID(device, reader)
    print("LEVEL \(status) \(peak.withLock { $0 })")
}

switch words.count > 1 ? words[1] : "" {
case "devices":
    let input = chosen(kAudioHardwarePropertyDefaultInputDevice)
    let output = chosen(kAudioHardwarePropertyDefaultOutputDevice)
    for device in devices() {
        let marks = (device == input ? " MICROPHONE" : "") + (device == output ? " OUTPUT" : "")
        print("DEVICE \(text(device, kAudioDevicePropertyDeviceUID)) | \(text(device, kAudioObjectPropertyName)) | in \(streams(device, kAudioObjectPropertyScopeInput)) out \(streams(device, kAudioObjectPropertyScopeOutput)) | \(nominalRate(device))\(marks)")
    }
case "prepare":
    let device = driver()
    guard
        let other = devices().first(where: {
            $0 != device && streams($0, kAudioObjectPropertyScopeOutput) > 0
                && !text($0, kAudioDevicePropertyDeviceUID).hasPrefix("NullAudio")
        })
    else {
        print("NO OTHER OUTPUT")
        exit(4)
    }
    var results = [choose(kAudioHardwarePropertyDefaultOutputDevice, other)]
    results.append(choose(kAudioHardwarePropertyDefaultSystemOutputDevice, other))
    var wanted = address(kAudioDevicePropertyNominalSampleRate), value = rate
    results.append(AudioObjectSetPropertyData(device, &wanted, 0, nil, 8, &value))
    results.append(choose(kAudioHardwarePropertyDefaultInputDevice, device))
    sleep(2)
    let isRight =
        chosen(kAudioHardwarePropertyDefaultInputDevice) == device
        && chosen(kAudioHardwarePropertyDefaultOutputDevice) == other && nominalRate(device) == rate
    print("\(isRight ? "PREPARED" : "NOT PREPARED") \(results)")
    exit(isRight ? 0 : 4)
case "listen":
    listen(on: driver(), for: words.count > 3 ? Double(words[3]) ?? 3 : 3)
case "play":
    guard words.count > 3, let noise = floats(words[3]) else { exit(2) }
    play(on: driver(), noise: noise)
default: exit(2)
}
