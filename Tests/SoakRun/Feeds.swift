import CoreGraphics
import CoreVideo
import Foundation
import RecallCore
import RecallEmbeddings
import RecallKit
import RecallStorage
import VideoToolbox

@testable import RecallAudio
@testable import RecallScreen

final class FileKeys: KeyStore, @unchecked Sendable {
    private let folder: URL
    init(_ folder: URL) { self.folder = folder }
    private func file(_ name: KeyName) -> URL {
        folder.appendingPathComponent("test-key-" + name.rawValue)
    }
    func readKey(named name: KeyName) throws -> Data? { try? Data(contentsOf: file(name)) }
    func addKey(_ key: Data, named name: KeyName) throws -> Bool {
        guard try readKey(named: name) == nil else { return false }
        try key.write(to: file(name), options: .atomic)
        return true
    }
}

final class TextFeed: ScreenSnapshotProvider, @unchecked Sendable {
    struct Shown { var title: String; var from: Date; var to: Date; var reads: Int }

    private let day: Day
    private let lock = NSLock()
    private var maker: ScreenMaker
    private var serial: Int
    private var last: ScreenSnapshot?
    private var shown: [Shown] = []
    private var windowSince = Date()
    private var reads = 0
    private let ledger: Ledger
    private var marks: [String] = []
    private var sinceMark = 0
    private var lastRead = Date.distantPast
    let place = WindowPlace(
        processID: 1, frame: CGRect(x: 0, y: 0, width: 1_028, height: 664), title: "Canvas"
    )

    init(day: Day, firstSerial: Int, ledger: Ledger) {
        self.day = day
        self.ledger = ledger
        serial = firstSerial
        maker = ScreenMaker(.document, serial: firstSerial)
    }

    var totalReads: Int { lock.withLock { reads } }

    private func readingTime() -> Double {
        let now = Date()
        guard day.recordsScreen(now) else { return 0 }
        if let left = day.untilStop(now, within: 2.5), Int.random(in: 0..<3) > 0 { return left + .random(in: 0.4...0.9) }
        return Bool.random() ? .random(in: 0.2...0.8) : 0
    }

    func snapshot() throws -> ScreenSnapshot? {
        Thread.sleep(forTimeInterval: readingTime())
        return lock.withLock {
            let now = Date()
            let late = day.tail(now)
            guard day.recordsScreen(now) || late else {
                last?.capturedAt = now
                return last
            }
            defer { lastRead = now }
            if now.timeIntervalSince(windowSince) > 150 || now.timeIntervalSince(lastRead) > 8 {
                serial += 1
                windowSince = now
                marks = []
                sinceMark = 0
                maker = ScreenMaker(Scene.allCases[serial % Scene.allCases.count], serial: serial)
            }
            reads += 1
            var next = maker.next(at: now)
            if serial % 7 == 3 {
                next.text = ""
                next.appName = "Canvas"
                next.bundleID = "test.example.canvas"
                next.windowTitle = "Canvas \(serial)"
                next.window = place
                if sinceMark % 5 == 0 { ledger.note("look", "1", at: now) }
                sinceMark += 1
            } else {
                if sinceMark % 5 == 0 || late {
                    let mark = Ledger.mark(now)
                    marks = marks.suffix(2) + [mark]
                    ledger.note(late ? "after-text" : "text", mark, at: now)
                }
                sinceMark += 1
                next.text += "\n" + marks.map { "mark " + $0 }.joined(separator: "\n")
            }
            if shown.last?.title == next.windowTitle {
                shown[shown.count - 1].to = now
                shown[shown.count - 1].reads += 1
            } else {
                shown.append(Shown(title: next.windowTitle, from: now, to: now, reads: 1))
            }
            last = next
            return next
        }
    }

    func takeFinished(before: Date) -> [Shown] {
        lock.withLock {
            let done = shown.filter { $0.to < before }
            shown.removeAll { $0.to < before }
            return done
        }
    }
}

final class ScreenFeed: FrameSource, WindowPixelSource, @unchecked Sendable {
    private let day: Day
    private let screen = SyntheticScreen(width: 2_056, height: 1_328)
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "soak.screen")
    private var send: (@Sendable (ScreenFrame) -> Void)?
    private var timer: (any DispatchSourceTimer)?
    private var latest: ScreenFrame?
    private var fed = 0
    private let ledger: Ledger

    init(day: Day, ledger: Ledger) {
        self.day = day
        self.ledger = ledger
    }

    var totalFed: Int { lock.withLock { fed } }

    func start(
        settings: FrameSourceSettings,
        onFrame: @escaping @Sendable (ScreenFrame) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 1)
        timer.setEventHandler { [weak self] in autoreleasepool { self?.tick() } }
        lock.withLock {
            send = onFrame
            self.timer = timer
        }
        timer.resume()
    }

    func stop() async {
        lock.withLock {
            send = nil
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let now = Date()
        let late = day.tail(now)
        guard day.recordsScreen(now) || late,
            let frame = screen.frame(at: now.timeIntervalSince(day.start), start: day.start)
        else { return }
        let deliver = lock.withLock {
            latest = frame
            if send != nil { fed += 1 }
            return send
        }
        if deliver != nil { ledger.note(late ? "after-picture" : "picture", "1", at: frame.capturedAt) }
        deliver?(frame)
    }

    func frontWindowID(for place: WindowPlace) -> UInt32? { 7 }
    func latestPictureTime(for request: WindowRequest) -> Date? {
        lock.withLock { latest?.capturedAt }
    }
    func picture(for request: WindowRequest) -> WindowPicture? {
        guard let frame = lock.withLock({ latest }) else { return nil }
        return Self.image(of: frame).map { WindowPicture(image: $0, capturedAt: frame.capturedAt) }
    }

    static func image(of frame: ScreenFrame) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame.pixelBuffer, options: nil, imageOut: &image)
        return image
    }
}

final class SoundFeed: AudioInput, @unchecked Sendable {
    private let day: Day
    private let stream: String
    private let voice: [Float]
    private let hush: [Float]
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var send: (@Sendable (AudioSamples) -> Void)?
    private var timer: (any DispatchSourceTimer)?
    private var at = 0
    private var sentUntil = Date()
    private var fed = 0.0
    private var lastTalk = Date.distantPast
    private var talkSince: Date?
    private let ledger: Ledger

    init(day: Day, stream: String, voice: [Float], offset: Int, ledger: Ledger) {
        self.day = day
        self.ledger = ledger
        self.stream = stream
        self.voice = voice
        at = offset % max(1, voice.count)
        queue = DispatchQueue(label: "soak.sound.\(stream)")
        var random = Seeded(state: 5)
        hush = (0..<8_000).map { _ in (Float(random.next() % 1_000) / 1_000 - 0.5) * 0.002 }
    }

    var talkedSeconds: Double { lock.withLock { fed } }
    var lastTalked: Date { lock.withLock { lastTalk } }

    func permission() -> AudioPermission { .granted }

    func start(
        onSamples: @escaping @Sendable (AudioSamples) -> Void,
        onStop: @escaping @Sendable (String) -> Void
    ) async throws {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock {
            send = onSamples
            self.timer = timer
            sentUntil = Date()
        }
        timer.resume()
    }

    func stop() async {
        lock.withLock {
            send = nil
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let behind = lock.withLock { send == nil ? 0 : Date().timeIntervalSince(sentUntil) }
        if behind > 1.5 { say("STALL \(stream) \(f(behind, 2)) s") }
        while true {
            let piece = lock.withLock { () -> (AudioSamples, @Sendable (AudioSamples) -> Void)? in
                guard let send, sentUntil.addingTimeInterval(0.5) <= Date() else { return nil }
                let start = sentUntil
                sentUntil = start.addingTimeInterval(0.5)
                var samples = hush
                let late = day.tail(start)
                if day.talks(stream, start) || late, !voice.isEmpty {
                    for index in samples.indices { samples[index] += voice[(at + index) % voice.count] }
                    at = (at + samples.count) % voice.count
                    fed += 0.5
                    lastTalk = sentUntil
                    let loud = loudness(samples)
                    if loud > 0.01 { ledger.note(late ? "after-sound" : "sound", stream, at: start, value: loud) }
                }
                return (AudioSamples(samples: samples, startedAt: start, heardAt: .now + .seconds(start.timeIntervalSinceNow)), send)
            }
            guard let piece else { return }
            piece.1(piece.0)
        }
    }
}

struct ScriptedEngine: TranscriptionEngine {
    let tier: HardwareTier
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        let seconds = Double(samples.count) / 16_000
        let mark = Int(samples.reduce(0) { $0 + abs($1) } * 1_000) % 100_000
        return [TranscriptSegment(start: 0.1, end: max(0.2, seconds - 0.1), text: "The review of plan \(mark) is on the budget list for this week.")]
    }
}

struct HashEngine: EmbeddingEngine {
    let modelID = "soak-384"
    let dimensions = 384
    let maxCharacters = 1_200
    func prepare() async throws {}
    func embed(_ texts: [String], as purpose: EmbeddingPurpose) async throws -> [[Float]] {
        texts.map { text in
            var random = Seeded(state: UInt64(bitPattern: Int64(text.utf8.reduce(7) { $0 &* 31 &+ Int($1) })))
            return (0..<384).map { _ in Float(random.next() % 1_000) / 1_000 }
        }
    }
}

@MainActor
final class FakeMac: SystemStateSource {
    var seen = SessionProbe.unlocked
    private var deliver: ((SystemEvent, SleepAcknowledgement?) -> Void)?
    func start(deliver: @escaping @MainActor (SystemEvent, SleepAcknowledgement?) -> Void) {
        self.deliver = deliver
    }
    func stop() { deliver = nil }
    func probe() -> SessionProbe { seen }
    func send(_ event: SystemEvent, acknowledge: SleepAcknowledgement? = nil) {
        deliver?(event, acknowledge)
    }
}

final class MemoryLockStore: LockCheckStore {
    private var value: LockCheckCalibration?
    func read() -> LockCheckCalibration? { value }
    func write(_ calibration: LockCheckCalibration?) { value = calibration }
}
