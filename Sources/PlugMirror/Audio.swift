import AVFoundation
import CoreMedia
import Foundation

/// Builds CMSampleBuffers from scrcpy AAC packets (raw AAC frames, config = AudioSpecificConfig).
final class AACSampleBuilder {
    private(set) var formatDescription: CMAudioFormatDescription?

    /// Returns nil for the config packet (it only sets the format).
    func sampleBuffer(for packet: MediaPacket) -> CMSampleBuffer? {
        if packet.isConfig {
            formatDescription = AACSampleBuilder.makeFormat(asc: packet.data)
            return nil
        }
        guard let format = formatDescription, !packet.data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        let count = packet.data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = packet.data.withUnsafeBytes { buf in
            CMBlockBufferReplaceDataBytes(with: buf.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(count))
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            presentationTimeStamp: CMTime(value: packet.pts, timescale: 1_000_000),
            packetDescriptions: &description, sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }

    static func makeFormat(asc: Data) -> CMAudioFormatDescription? {
        guard asc.count >= 2 else { return nil }
        let b0 = asc[asc.startIndex], b1 = asc[asc.startIndex + 1]
        let objectType = UInt32(b0 >> 3)
        let freqIndex = Int((b0 & 0x07) << 1 | b1 >> 7)
        let channels = UInt32((b1 >> 3) & 0x0F)
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let sampleRate = freqIndex < rates.count ? rates[freqIndex] : 48000
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: objectType,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: channels == 0 ? 2 : channels, mBitsPerChannel: 0, mReserved: 0)
        let cookie = esdsCookie(asc: asc)
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { buf in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: cookie.count, magicCookie: buf.baseAddress,
                                           extensions: nil, formatDescriptionOut: &format)
        }
        Log.info("AAC format \(sampleRate) Hz, \(asbd.mChannelsPerFrame) ch, object \(objectType), status \(status)")
        return status == noErr ? format : nil
    }

    /// MPEG-4 ES_Descriptor wrapping the AudioSpecificConfig: the magic cookie layout
    /// CoreAudio uses for AAC (same as the payload of an MP4 `esds` box).
    static func esdsCookie(asc: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: Data) -> Data {
            var d = Data([tag])
            let len = body.count
            d.append(contentsOf: [0x80 | UInt8((len >> 21) & 0x7F), 0x80 | UInt8((len >> 14) & 0x7F),
                                  0x80 | UInt8((len >> 7) & 0x7F), UInt8(len & 0x7F)])
            d.append(body)
            return d
        }
        let decSpecific = descriptor(0x05, asc)
        var decConfig = Data([0x40, 0x15, 0x00, 0x00, 0x00])            // AAC, audio stream, buffer size
        decConfig.append(contentsOf: [0x00, 0x01, 0xF4, 0x00, 0x00, 0x01, 0xF4, 0x00]) // max / avg bitrate
        decConfig.append(decSpecific)
        var es = Data([0x00, 0x00, 0x00])                                  // ES_ID, flags
        es.append(descriptor(0x04, decConfig))
        es.append(descriptor(0x06, Data([0x02])))
        return descriptor(0x03, es)
    }
}

/// One audio session per device, shared by playback and recording; stopped when nobody needs it.
final class AudioHub: @unchecked Sendable {
    static let shared = AudioHub()

    final class Consumer: @unchecked Sendable {
        let onSample: (CMSampleBuffer) -> Void
        let onFailure: (String) -> Void
        init(onSample: @escaping (CMSampleBuffer) -> Void, onFailure: @escaping (String) -> Void) {
            self.onSample = onSample
            self.onFailure = onFailure
        }
    }

    private final class Entry {
        let session: ServerSession
        let builder = AACSampleBuilder()
        var consumers: [ObjectIdentifier: Consumer] = [:]
        init(session: ServerSession) { self.session = session }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func add(_ consumer: Consumer, serial: String, audioDup: Bool) {
        lock.lock()
        if let entry = entries[serial] {
            entry.consumers[ObjectIdentifier(consumer)] = consumer
            lock.unlock()
            return
        }
        let session = ServerSession(serial: serial, options: .audio(dup: audioDup), label: "\(serial)/audio")
        let entry = Entry(session: session)
        entry.consumers[ObjectIdentifier(consumer)] = consumer
        entries[serial] = entry
        lock.unlock()

        session.onAudioPacket = { [weak self, weak entry] packet in
            guard let self, let entry, let sample = entry.builder.sampleBuffer(for: packet) else { return }
            self.lock.lock()
            let consumers = Array(entry.consumers.values)
            self.lock.unlock()
            for c in consumers { c.onSample(sample) }
        }
        session.onClosed = { [weak self, weak entry] end in
            guard let self, let entry else { return }
            self.lock.lock()
            let consumers = Array(entry.consumers.values)
            if self.entries[serial] === entry { self.entries[serial] = nil }
            self.lock.unlock()
            for c in consumers { c.onFailure(end.message) }
        }
        session.start()
    }

    func remove(_ consumer: Consumer, serial: String) {
        lock.lock()
        guard let entry = entries[serial] else { lock.unlock(); return }
        entry.consumers[ObjectIdentifier(consumer)] = nil
        let stop = entry.consumers.isEmpty
        if stop { entries[serial] = nil }
        lock.unlock()
        if stop { entry.session.stop() }
    }
}

/// Plays a device's audio with AVSampleBufferAudioRenderer, timed by packet PTS.
final class AudioPlayer: @unchecked Sendable {
    let serial: String
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "PlugMirror.audioPlayer")
    private var consumer: AudioHub.Consumer?
    private var started = false
    private var lastPTS = CMTime.invalid
    /// Latency kept in front of the newest packet, absorbing USB / scheduling jitter.
    private let buffer = CMTime(value: 150, timescale: 1000)
    var onFailure: ((String) -> Void)?
    private(set) var enqueuedCount = 0

    init(serial: String, muted: Bool = false) {
        self.serial = serial
        renderer.isMuted = muted
        synchronizer.addRenderer(renderer)
    }

    /// Diagnostics for development tests.
    var debugState: String {
        queue.sync {
            "enqueued=\(enqueuedCount) status=\(renderer.status.rawValue) error=\(String(describing: renderer.error)) " +
            "clock=\(CMTimeGetSeconds(synchronizer.currentTime())) last=\(CMTimeGetSeconds(lastPTS))"
        }
    }

    func start(audioDup: Bool) {
        let consumer = AudioHub.Consumer(
            onSample: { [weak self] sample in self?.queue.async { self?.enqueue(sample) } },
            onFailure: { [weak self] message in self?.onFailure?(message) })
        self.consumer = consumer
        AudioHub.shared.add(consumer, serial: serial, audioDup: audioDup)
    }

    func stop() {
        if let consumer { AudioHub.shared.remove(consumer, serial: serial) }
        consumer = nil
        queue.async { [renderer, synchronizer] in
            synchronizer.setRate(0, time: .zero)
            renderer.flush()
        }
    }

    private func enqueue(_ sample: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if renderer.status == .failed {
            Log.error("audio renderer failed: \(String(describing: renderer.error))")
            renderer.flush()
            started = false
        }
        let now = synchronizer.currentTime()
        if !started {
            synchronizer.setRate(1, time: CMTimeSubtract(pts, buffer))
            started = true
        } else {
            let ahead = CMTimeGetSeconds(CMTimeSubtract(pts, now))
            // Re-anchor when the device and Mac clocks drift apart or the queue starves.
            if ahead > 0.5 || ahead < 0 {
                synchronizer.setRate(1, time: CMTimeSubtract(pts, buffer))
            }
        }
        lastPTS = pts
        enqueuedCount += 1
        renderer.enqueue(sample)
    }
}
