import AVFoundation
import QuartzCore
import CoreMedia
import Foundation

/// Hands the mirroring session's video to a recording that shares it. The session's reader
/// thread calls `size` and `packet` in stream order; the attached owner gets them.
final class VideoTap: @unchecked Sendable {
    struct Handlers {
        let onSize: (Int, Int) -> Void
        let onPacket: (MediaPacket) -> Void
        /// The stream ended (disconnect, or mirroring restarted); the message is localized.
        let onEnd: (String) -> Void
    }

    private let lock = NSLock()
    private var owner: ObjectIdentifier?
    private var handlers: Handlers?

    func attach(_ owner: AnyObject, _ handlers: Handlers) {
        lock.lock()
        self.owner = ObjectIdentifier(owner)
        self.handlers = handlers
        lock.unlock()
    }

    /// Detaches `owner` only, so a late call can't detach whoever attached after it.
    func detach(_ owner: AnyObject) {
        lock.lock()
        if self.owner == ObjectIdentifier(owner) {
            self.owner = nil
            handlers = nil
        }
        lock.unlock()
    }

    func size(_ width: Int, _ height: Int) { current()?.onSize(width, height) }
    func packet(_ packet: MediaPacket) { current()?.onPacket(packet) }

    /// Tells the attached owner the stream ended, and detaches it.
    func end(_ message: String) {
        lock.lock()
        let h = handlers
        owner = nil
        handlers = nil
        lock.unlock()
        h?.onEnd(message)
    }

    private func current() -> Handlers? {
        lock.lock(); defer { lock.unlock() }
        return handlers
    }
}

/// Records the screen straight into MP4 with AVAssetWriter, without re-encoding.
/// Video comes from the mirroring session when it already streams at the size to record
/// (a video reset gives the file a fresh key frame to start on), otherwise from a separate
/// session (control=false, orientation locked). Optional audio comes from the shared AudioHub session.
final class Recorder: @unchecked Sendable {
    /// The mirroring session's video, offered when it streams at the size to record.
    struct MirrorStream {
        let tap: VideoTap
        /// Restarts the session's encoder, which then sends a new codec config and key frame.
        let resetVideo: () -> Void
    }

    let serial: String
    let startDate = Date()
    let tempURL: URL
    let includeAudio: Bool
    let expectedLongSide: Int

    /// Background thread: the encoded size (may be smaller if the encoder could not do the requested size).
    var onVideoSize: ((Int, Int) -> Void)?
    /// Background thread: recording can't go on (device unplugged, screen size changed, …).
    /// The owner should stop the recorder, which keeps what was recorded so far.
    var onInterrupted: ((String) -> Void)?
    /// Background thread: audio could not be captured; recording continues without it.
    var onAudioUnavailable: ((String) -> Void)?

    /// How long to wait for a key frame after resetting the mirroring stream before
    /// falling back to a separate session.
    static let mirrorKeyFrameTimeout: TimeInterval = 3

    private let maxSize: Int
    private let mirror: MirrorStream?
    private let queue = DispatchQueue(label: "PlugMirror.recorder")
    private var audioConsumer: AudioHub.Consumer?
    private let audioDup: Bool

    private let lock = NSLock()
    // Guarded by `lock`.
    private var session: ServerSession?
    private var stopRequested = false

    // All below accessed on `queue` only.
    private var builder = H264SampleBuilder()
    /// Video comes from the mirroring stream (until a fallback to a separate session).
    private var fromMirror: Bool
    /// Size the mirroring stream had when the file started, from its session packet.
    private var mirrorSize: (Int, Int)?
    /// The stream can no longer go into this file; the owner was told to stop.
    private var interrupted = false
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var videoFormat: CMFormatDescription?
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

    init(serial: String, maxSize: Int, expectedLongSide: Int, includeAudio: Bool, audioDup: Bool,
         mirror: MirrorStream? = nil) {
        self.serial = serial
        self.maxSize = maxSize
        self.includeAudio = includeAudio
        self.audioDup = audioDup
        self.expectedLongSide = expectedLongSide
        self.mirror = mirror
        fromMirror = mirror != nil
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PlugMirror", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempURL = dir.appendingPathComponent("recording-\(UUID().uuidString).mp4")
    }

    func start() {
        if let mirror {
            mirror.tap.attach(self, .init(
                onSize: { [weak self] w, h in self?.queue.async { self?.mirrorSizeChanged(w, h) } },
                onPacket: { [weak self] packet in self?.queue.async { self?.handleVideo(packet, fromMirror: true) } },
                onEnd: { [weak self] message in self?.queue.async { self?.interrupt(message) } }))
            mirror.resetVideo()
            Log.info("[\(serial)] recording from the mirroring stream")
            queue.asyncAfter(deadline: .now() + Self.mirrorKeyFrameTimeout) { [weak self] in
                self?.fallBackIfNoKeyFrame()
            }
        } else {
            startSession()
        }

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
        lock.lock()
        stopRequested = true
        let s = session
        lock.unlock()
        s?.stop()
        mirror?.tap.detach(self)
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

    /// The separate recording session: from the start, or when the mirroring stream doesn't deliver.
    private func startSession() {
        lock.lock()
        guard !stopRequested, session == nil else { lock.unlock(); return }
        let s = ServerSession(serial: serial, options: .recording(maxSize: maxSize), label: "\(serial)/record")
        session = s
        lock.unlock()
        s.onVideoSize = { [weak self] w, h in self?.onVideoSize?(w, h) }
        s.onVideoPacket = { [weak self] packet in
            self?.queue.async { self?.handleVideo(packet, fromMirror: false) }
        }
        s.onClosed = { [weak self] end in self?.onInterrupted?(end.message) }
        s.start()
    }

    // MARK: queue

    private func fallBackIfNoKeyFrame() {
        guard fromMirror, !finished, !interrupted, writer == nil, pendingVideo.isEmpty else { return }
        Log.error("[\(serial)] no key frame from the mirroring stream; recording with a separate session")
        mirror?.tap.detach(self)
        fromMirror = false
        mirrorSize = nil
        builder = H264SampleBuilder()
        startSession()
    }

    private func mirrorSizeChanged(_ width: Int, _ height: Int) {
        guard fromMirror, !finished, !interrupted else { return }
        if writer == nil && pendingVideo.isEmpty {
            // Before the first key frame: the new session started by the reset.
            mirrorSize = (width, height)
            onVideoSize?(width, height)
        } else if let size = mirrorSize, size.0 != width || size.1 != height {
            interrupt(String(localized: "The screen size changed"))
        }
    }

    private func interrupt(_ message: String) {
        guard !interrupted, !finished else { return }
        interrupted = true
        mirror?.tap.detach(self)
        Log.info("[\(serial)] recording interrupted: \(message)")
        onInterrupted?(message)
    }

    private func handleVideo(_ packet: MediaPacket, fromMirror source: Bool) {
        // Packets queued just before a fallback belong to the stream that was dropped.
        guard source == fromMirror else { return }
        if !packet.isConfig {
            deviceClockOffset = Double(packet.pts) / 1_000_000 - CACurrentMediaTime()
        }
        guard !finished, !interrupted,
              let sample = builder.sampleBuffer(for: packet, displayImmediately: false) else { return }
        if fromMirror, let first = videoFormat ?? pendingVideo.first.flatMap(CMSampleBufferGetFormatDescription),
           let format = CMSampleBufferGetFormatDescription(sample),
           !CMFormatDescriptionEqual(first, otherFormatDescription: format) {
            // The encoder restarted with other parameters; one file can't hold both.
            interrupt(String(localized: "The screen size changed"))
            return
        }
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
              let format = CMSampleBufferGetFormatDescription(first) else { return }
        do {
            let w = try AVAssetWriter(outputURL: tempURL, fileType: .mp4)
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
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
            videoFormat = format
            startPTS = start
            Log.info("[\(serial)] recording to \(tempURL.lastPathComponent), audio=\(audioInput != nil), source=\(fromMirror ? "mirror" : "separate session")")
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
