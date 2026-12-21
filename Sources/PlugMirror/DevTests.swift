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
#endif
