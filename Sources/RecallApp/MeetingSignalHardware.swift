import AppKit
import CoreAudio
import Darwin
import IOKit.pwr_mgt

nonisolated enum MeetingSignalHardware {
    struct Activity {
        var processes: [MeetingSignalProcess] = []
        var meets: [MeetSource] = []
        var playing: Set<Int32> = []
    }

    struct SoundUser {
        let pid: Int32
        let bundle: String?
        let input: Bool
        let output: Bool
    }

    static let capturePath = "/usr/libexec/replayd"

    static func path(of pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    static func runs(
        _ pid: Int32,
        as bundle: String,
        ask: (Int32) -> NSRunningApplication? = CallApp.ask
    ) -> Bool {
        guard let running = CallApp.running(pid, ask: ask) else { return false }
        return !running.isTerminated && running.bundleIdentifier == bundle
    }

    static func sample(
        enabled: Set<MeetingApp>,
        access: () -> MeetingAccess?,
        note: MeetingSignalReader.Note
    ) -> MeetingSignalSnapshot? {
        guard #available(macOS 14.2, *) else { return nil }
        return sample(
            enabled: enabled,
            access: access,
            users: soundUsers,
            held: heldAssertions,
            note: note
        )
    }

    static func sample(
        enabled: Set<MeetingApp>,
        access: () -> MeetingAccess?,
        users: () -> [SoundUser]?,
        held: () -> [NSNumber: [[String: Any]]]?,
        note: MeetingSignalReader.Note = { _ in }
    ) -> MeetingSignalSnapshot? {
        let meet = enabled.contains(.meet)
        guard let users = users() ?? users() else {
            note(.soundList)
            return nil
        }
        guard let activity = activity(of: users, meet: meet, note: note) else { return nil }
        guard let held = held() else {
            note(.powerList)
            return nil
        }
        guard let assertions = assertions(in: held) else {
            note(.powerEntry)
            return nil
        }
        var snapshot = MeetingSignalSnapshot(
            processes: activity.processes,
            assertions: assertions,
            zoomCalls: activity.processes.filter { $0.endpoint.app == .zoom && $0.input }
                .compactMap { ZoomCall.call(of: $0.endpoint.pid) }
        )
        if enabled.contains(.zoom) {
            snapshot.zoomGap = ZoomGap.shared.check(
                snapshot.zoomCalls,
                isQuiet: activity.processes.isEmpty
            )
        }
        if meet {
            snapshot.meet = MeetCall.shared.check(
                MeetCall.only(activity.meets),
                playing: activity.playing,
                connected: connections(in: held),
                access: access
            )
        }
        return snapshot
    }

    @available(macOS 14.2, *)
    private static func soundUsers() -> [SoundUser]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
            size % 4 == 0, size <= 65_536
        else { return nil }
        guard size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        let capacity = size
        let status = objects.withUnsafeMutableBytes {
            guard let base = $0.baseAddress else { return OSStatus(-1) }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, base)
        }
        guard status == noErr, size == capacity else { return nil }
        var users: [SoundUser] = []
        for object in objects {
            guard let input = number(object, kAudioProcessPropertyIsRunningInput),
                let output = number(object, kAudioProcessPropertyIsRunningOutput),
                input <= 1, output <= 1
            else { return nil }
            guard input > 0 || output > 0 else { continue }
            guard let rawPID = number(object, kAudioProcessPropertyPID),
                rawPID > 0, rawPID <= UInt32(Int32.max)
            else { return nil }
            let bundle = bundle(object)
            if bundle == nil, number(object, kAudioProcessPropertyPID) == nil { return nil }
            users.append(
                SoundUser(
                    pid: Int32(rawPID),
                    bundle: bundle,
                    input: input > 0,
                    output: output > 0
                )
            )
        }
        return users
    }

    static func activity(
        of users: [SoundUser],
        meet: Bool,
        path: (Int32) -> String? = MeetingSignalHardware.path,
        runs: (Int32, String) -> Bool = { MeetingSignalHardware.runs($0, as: $1) },
        browser: (Int32, String) -> MeetSource? = { MeetSource(audio: $0, bundle: $1) },
        note: MeetingSignalReader.Note = { _ in }
    ) -> Activity? {
        var result = Activity()
        for user in users {
            if user.pid == ProcessInfo.processInfo.processIdentifier { continue }
            if path(user.pid) == capturePath { continue }
            guard let bundle = user.bundle else {
                note(.namelessProgram)
                return nil
            }
            guard let app = MeetingApp.allCases.first(where: { $0.bundleID == bundle }) else {
                let source = meet ? browser(user.pid, bundle) : nil
                guard user.input else {
                    if let source { result.playing.insert(source.pid) }
                    continue
                }
                guard let source else {
                    let isBrowser = meet && MeetBrowser(audioBundle: bundle) != nil
                    note(isBrowser ? .callAppLookup : .otherMicrophone)
                    return nil
                }
                result.meets.append(source)
                result.processes.append(
                    MeetingSignalProcess(
                        endpoint: MeetingEndpoint(app: .meet, pid: source.pid),
                        input: true,
                        output: user.output
                    )
                )
                continue
            }
            guard runs(user.pid, bundle) else {
                note(.callAppLookup)
                return nil
            }
            result.processes.append(
                MeetingSignalProcess(
                    endpoint: MeetingEndpoint(app: app, pid: user.pid),
                    input: user.input,
                    output: user.output
                )
            )
        }
        result.processes.sort { $0.endpoint.pid < $1.endpoint.pid }
        return result
    }

    private static func address(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
        -> UInt32?
    {
        var address = address(selector)
        var value: UInt32 = 0
        var size: UInt32 = 4
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
            size == 4, value <= UInt32(Int32.max)
        else { return nil }
        return value
    }

    @available(macOS 14.2, *)
    private static func bundle(_ object: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value?.takeRetainedValue() as String?
    }

    private static func heldAssertions() -> [NSNumber: [[String: Any]]]? {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let raw else { return nil }
        return raw.takeRetainedValue() as? [NSNumber: [[String: Any]]]
    }

    static func connections(in held: [NSNumber: [[String: Any]]]) -> Set<Int32> {
        Set(
            held.compactMap { pid, entries in
                let connected = entries.contains { entry in
                    entry[kIOPMAssertionNameKey] as? String == MeetCall.connectionName
                        && (entry[kIOPMAssertionLevelKey] as? NSNumber)?.intValue
                            == Int(kIOPMAssertionLevelOn)
                }
                return connected ? pid.int32Value : nil
            }
        )
    }

    private static func assertions(in dictionary: [NSNumber: [[String: Any]]])
        -> [MeetingSignalAssertion]?
    {
        var result: [MeetingSignalAssertion] = []
        for (pid, entries) in dictionary {
            for entry in entries {
                guard let name = entry[kIOPMAssertionNameKey] as? String,
                    let type = entry[kIOPMAssertionTypeKey] as? String,
                    let level = entry[kIOPMAssertionLevelKey] as? NSNumber
                else { return nil }
                guard MeetingApp.allCases.contains(where: { $0.callAssertionName == name }) else {
                    continue
                }
                guard pid.int64Value > 0, pid.int64Value <= Int64(Int32.max) else { return nil }
                result.append(
                    MeetingSignalAssertion(
                        pid: pid.int32Value,
                        name: name,
                        type: type,
                        level: level.intValue
                    )
                )
            }
        }
        return result.sorted {
            if $0.pid != $1.pid { return $0.pid < $1.pid }
            if $0.name != $1.name { return $0.name < $1.name }
            if $0.type != $1.type { return $0.type < $1.type }
            return $0.level < $1.level
        }
    }
}
