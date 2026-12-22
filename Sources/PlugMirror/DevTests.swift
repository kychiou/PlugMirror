#if DEBUG
import AppKit
import AVFoundation

/// Headless checks used during development (launch arguments), no UI involved. Debug builds only.
@MainActor
enum DevTests {
    /// `--record-test <serial> <seconds> <scale%> <audio 0|1> <output.mp4>`
    static func runIfRequested() -> Bool {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--record-test"), i + 5 < args.count {
            recordTest(serial: args[i + 1], seconds: Double(args[i + 2]) ?? 5, scale: Int(args[i + 3]) ?? 100,
                       audio: args[i + 4] == "1", output: URL(fileURLWithPath: args[i + 5]))
            return true
        }
        if let i = args.firstIndex(of: "--audio-test"), i + 2 < args.count {
            audioTest(serial: args[i + 1], seconds: Double(args[i + 2]) ?? 4)
            return true
        }
        return false
    }

    private static func recordTest(serial: String, seconds: Double, scale: Int, audio: Bool, output: URL) {
        Task {
            guard let info = await DeviceInfo.load(serial: serial) else { Log.error("test: no info"); NSApp.terminate(nil); return }
            let maxSize = DeviceSettings.maxSize(longSide: info.longSide, percent: scale)
            let r = Recorder(serial: serial, maxSize: maxSize, expectedLongSide: maxSize == 0 ? info.longSide : maxSize,
                             includeAudio: audio, audioDup: info.supportsAudioDup)
            r.onVideoSize = { w, h in Log.info("test: record size \(w)x\(h)") }
            r.onAudioUnavailable = { Log.error("test: audio unavailable: \($0)") }
            r.onInterrupted = { Log.error("test: interrupted: \($0)") }
            r.start()
            try? await Task.sleep(for: .seconds(seconds))
            r.stop { result in
                switch result {
                case .success(let url):
                    try? FileManager.default.removeItem(at: output)
                    try? FileManager.default.moveItem(at: url, to: output)
                    Log.info("test: recorded \(output.path)")
                case .failure(let e):
                    Log.error("test: record failed \(e)")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            }
        }
    }

    private static func audioTest(serial: String, seconds: Double) {
        Task {
            guard let info = await DeviceInfo.load(serial: serial) else { NSApp.terminate(nil); return }
            let player = AudioPlayer(serial: serial, muted: true)
            player.onFailure = { Log.error("test: audio failure \($0)") }
            player.start(audioDup: info.supportsAudioDup)
            for _ in 0..<Int(seconds) {
                try? await Task.sleep(for: .seconds(1))
                Log.info("test: audio \(player.debugState)")
            }
            player.stop()
            try? await Task.sleep(for: .seconds(1))
            NSApp.terminate(nil)
        }
    }
}

extension DevTests {
    /// `--record-ui-test <seconds> <scale%> <out.mp4>` (with `--open <serial>`): once the window
    /// streams, records through it as the Record button would (sharing the mirroring stream when the
    /// sizes match), saves to <out.mp4> instead of showing the save panel, then quits.
    /// `--test-audio` includes audio; `--test-rotate` rotates the device 2 s in;
    /// `--test-skip-reset` makes sharing the stream fail, to exercise the fallback.
    static var recordUITestOutput: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--record-ui-test"), i + 3 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 3])
    }

    static var recordUITestStarted = false
}

extension DeviceWindowController {
    func runRecordUITestIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--record-ui-test"), i + 3 < args.count,
              !DevTests.recordUITestStarted else { return }
        DevTests.recordUITestStarted = true
        let seconds = Double(args[i + 1]) ?? 5
        let scale = Int(args[i + 2]) ?? 100
        Task {
            try? await Task.sleep(for: .seconds(1))
            startRecording(scalePercent: scale, includeAudio: args.contains("--test-audio"))
            if args.contains("--test-rotate") {
                try? await Task.sleep(for: .seconds(2))
                Log.info("test: rotate")
                send(Control.rotateDevice())
            }
            try? await Task.sleep(for: .seconds(seconds))
            if recorder != nil { stopRecording() }
        }
    }
}
#endif
