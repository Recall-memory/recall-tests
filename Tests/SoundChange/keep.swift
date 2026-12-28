import AVFoundation
import ScreenCaptureKit

setbuf(stdout, nil)
let place = ProcessInfo.processInfo.environment
guard place["GITHUB_ACTIONS"] == "true", place["RUNNER_ENVIRONMENT"] == "github-hosted" else {
    print("Only for GitHub's Macs.")
    exit(3)
}

final class Levels: NSObject, SCStreamOutput, @unchecked Sendable {
    private var sum = 0.0
    private var count = 0

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        try? sample.withAudioBufferList { list, _ in
            guard let buffer = list.first, let data = buffer.mData else { return }
            let values = UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: Float.self),
                count: Int(buffer.mDataByteSize) / 4
            )
            for value in values {
                sum += Double(value * value)
                count += 1
                if count == 1_600 {
                    let level = 10 * log10(max(sum / 1_600, 1e-12))
                    print(String(format: "LEVEL %.3f %.1f", Date().timeIntervalSince1970, level))
                    (sum, count) = (0, 0)
                }
            }
        }
    }
}

let levels = Levels()
Task.detached {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else { exit(4) }
        let setup = SCStreamConfiguration()
        setup.capturesAudio = true
        setup.sampleRate = 16_000
        setup.channelCount = 1
        setup.width = 2
        setup.height = 2
        let stream = SCStream(
            filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []),
            configuration: setup,
            delegate: nil
        )
        try stream.addStreamOutput(levels, type: .audio, sampleHandlerQueue: DispatchQueue(label: "levels"))
        try await stream.startCapture()
        print("LISTENING")
        try await Task.sleep(nanoseconds: 1_800_000_000_000)
        exit(0)
    } catch {
        print("FAILED \(error.localizedDescription)")
        exit(4)
    }
}
RunLoop.main.run()
