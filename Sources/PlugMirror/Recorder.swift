import AVFoundation
import QuartzCore
import CoreMedia
import Foundation

/// Records a separate video session (control=false, orientation locked) straight into MP4
/// with AVAssetWriter, without re-encoding. Optional audio comes from the shared AudioHub session.
final class Recorder: @unchecked Sendable {
    let serial: String
    let startDate = Date()
    let tempURL: URL
    let includeAudio: Bool
    let expectedLongSide: Int

    /// Background thread: the encoded size (may be smaller if the encoder could not do the requested size).
    var onVideoSize: ((Int, Int) -> Void)?
    /// Background thread: the video session ended on its own (e.g. device unplugged).
    var onInterrupted: ((String) -> Void)?
    /// Background thread: audio could not be captured; recording continues without it.
    var onAudioUnavailable: ((String) -> Void)?

    private let session: ServerSession
    private let queue = DispatchQueue(label: "PlugMirror.recorder")
    private let builder = H264SampleBuilder()
    private var audioConsumer: AudioHub.Consumer?
    private let audioDup: Bool

    // All below accessed on `queue` only.
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pendingVideo: [CMSampleBuffer] = []
    private var audioFormat: CMFormatDescription?
    private var audioGaveUp = false
    private var startPTS: CMTime?
    private var lastVideoPTS = CMTime.invalid
    /// Device PTS (seconds) minus host time when the latest video packet arrived; maps "now" onto the device clock.
    private var deviceClockOffset: Double?
    private var finished = false
    private(set) var videoFrames = 0

    init(serial: String, maxSize: Int, expectedLongSide: Int, includeAudio: Bool, audioDup: Bool) {
        self.serial = serial
        self.includeAudio = includeAudio
        self.audioDup = audioDup
        self.expectedLongSide = expectedLongSide
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PlugMirror", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempURL = dir.appendingPathComponent("recording-\(UUID().uuidString).mp4")

        session = ServerSession(serial: serial, options: .recording(maxSize: maxSize), label: "\(serial)/record")
    }

    func start() {
        session.onVideoSize = { [weak self] w, h in self?.onVideoSize?(w, h) }
        session.onVideoPacket = { [weak self] packet in
            self?.queue.async { self?.handleVideo(packet) }
        }
        session.onClosed = { [weak self] end in self?.onInterrupted?(end.message) }
        session.start()

        if includeAudio {
            let consumer = AudioHub.Consumer(
                onSample: { [weak self] sample in self?.queue.async { self?.handleAudio(sample) } },
                onFailure: { [weak self] message in
                    self?.queue.async { self?.audioFailed(message) }
                })
            audioConsumer = consumer
            AudioHub.shared.add(consumer, serial: serial, audioDup: audioDup)
            // Do not hold the video back forever if audio never shows up.
            queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.writer == nil, self.audioFormat == nil, self.includeAudio else { return }
                self.audioFailed(String(localized: "Timed out"))
            }
        }
    }

    /// Stops capturing and finalizes the file. Completion on the main queue.
    func stop(completion: @escaping (Result<URL, Error>) -> Void) {
        let stopHostTime = CACurrentMediaTime()
        session.stop()
        if let audioConsumer { AudioHub.shared.remove(audioConsumer, serial: serial) }
        audioConsumer = nil
        queue.async { [self] in
            finished = true
            if writer == nil && !pendingVideo.isEmpty {
                // Audio never arrived: write what we have without it.
                startWriter()
            }
            guard let writer, writer.status == .writing else {
                let error = writer?.error ?? ADBError(String(localized: "Nothing was recorded"))
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            if lastVideoPTS.isValid {
                // A static screen produces no new frames: end at the moment Stop was pressed,
                // so the last frame is held instead of the file ending early.
                var end = CMTimeAdd(lastVideoPTS, CMTime(value: 1, timescale: 30))
                if let offset = deviceClockOffset {
                    let stopOnDevice = CMTime(seconds: stopHostTime + offset, preferredTimescale: 1_000_000)
                    end = CMTimeMaximum(end, stopOnDevice)
                }
                writer.endSession(atSourceTime: end)
            }
            writer.finishWriting { [self] in
                let result: Result<URL, Error> = writer.status == .completed
                    ? .success(tempURL)
                    : .failure(writer.error ?? ADBError(String(localized: "Couldn't finish the recording file")))
                Log.info("[\(serial)] recording finished: \(videoFrames) frames, status \(writer.status.rawValue)")
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    // MARK: queue

    private func handleVideo(_ packet: MediaPacket) {
        if !packet.isConfig {
            deviceClockOffset = Double(packet.pts) / 1_000_000 - CACurrentMediaTime()
        }
        guard !finished, let sample = builder.sampleBuffer(for: packet, displayImmediately: false) else { return }
        if writer == nil {
            // The file must start on a key frame; scrcpy sends one at the start of each capture session.
            if pendingVideo.isEmpty && !packet.isKeyFrame { return }
            pendingVideo.append(sample)
            if !includeAudio || audioFormat != nil || audioGaveUp {
                startWriter()
            }
            return
        }
        appendVideo(sample)
    }

    private func handleAudio(_ sample: CMSampleBuffer) {
        guard !finished else { return }
        if audioFormat == nil {
            audioFormat = CMSampleBufferGetFormatDescription(sample)
            if writer == nil && !pendingVideo.isEmpty { startWriter() }
        }
        guard let writer, writer.status == .writing, let audioInput, let start = startPTS else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard CMTimeCompare(pts, start) >= 0 else { return }
        if audioInput.isReadyForMoreMediaData {
            audioInput.append(sample)
        }
    }

    private func audioFailed(_ message: String) {
        guard !audioGaveUp, audioFormat == nil else { return }
        audioGaveUp = true
        Log.error("[\(serial)] recording without audio: \(message)")
        onAudioUnavailable?(message)
        if writer == nil && !pendingVideo.isEmpty { startWriter() }
    }

    private func startWriter() {
        guard writer == nil, let first = pendingVideo.first,
              let videoFormat = CMSampleBufferGetFormatDescription(first) else { return }
        do {
            let w = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
            v.expectsMediaDataInRealTime = true
            guard w.canAdd(v) else { throw ADBError(String(localized: "Couldn't add the video track")) }
            w.add(v)
            if let audioFormat {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
                a.expectsMediaDataInRealTime = true
                if w.canAdd(a) { w.add(a); audioInput = a } else { Log.error("cannot add audio input") }
            }
            guard w.startWriting() else { throw w.error ?? ADBError(String(localized: "Couldn't start writing")) }
            let start = CMSampleBufferGetPresentationTimeStamp(first)
            w.startSession(atSourceTime: start)
            writer = w
            videoInput = v
            startPTS = start
            Log.info("[\(serial)] recording to \(tempURL.lastPathComponent), audio=\(audioInput != nil)")
            let pending = pendingVideo
            pendingVideo = []
            for s in pending { appendVideo(s) }
        } catch {
            Log.error("[\(serial)] AVAssetWriter: \(error)")
            pendingVideo = []
            finished = true
            onInterrupted?(String(localized: "Couldn't create the recording file: \(error.localizedDescription)"))
        }
    }

    private func appendVideo(_ sample: CMSampleBuffer) {
        guard let videoInput, writer?.status == .writing else { return }
        if videoInput.isReadyForMoreMediaData {
            if videoInput.append(sample) {
                videoFrames += 1
                lastVideoPTS = CMSampleBufferGetPresentationTimeStamp(sample)
            } else {
                Log.error("[\(serial)] video append failed: \(String(describing: writer?.error))")
            }
        }
    }
}
