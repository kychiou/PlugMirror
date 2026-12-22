import CoreMedia
import Foundation
import VideoToolbox

/// Decodes the mirroring stream's H.264 samples with VideoToolbox and hands out each frame,
/// marked to display immediately.
///
/// AVSampleBufferDisplayLayer can decode H.264 itself, but after a couple of slow decodes
/// (a busy Mac) its decoder starts dropping every frame except key frames and doesn't recover,
/// so the picture freezes. Decoding here keeps every frame: a slow decode only delays.
///
/// Call `decode` from one thread at a time (the session's reader thread).
final class VideoDecoder: @unchecked Sendable {
    private let label: String
    private let onFrame: (CMSampleBuffer) -> Void
    private let onNeedKeyFrame: () -> Void

    private var session: VTDecompressionSession?
    private var outputFormat: CMVideoFormatDescription?
    /// At the start and after an error: frames are skipped until a key frame, which needs nothing before it.
    private var waitingForKeyFrame = true
    private var lastKeyFrameRequest: TimeInterval?
    /// Set by the output handler, which runs before the decode call returns.
    private var handlerStatus = noErr

    /// Asks for a key frame at most this often; the encoder also sends one every 10 seconds.
    static let keyFrameRequestInterval: TimeInterval = 2

    /// - Parameters:
    ///   - onFrame: Called with each decoded frame, before `decode` returns.
    ///   - onNeedKeyFrame: Decoding failed and needs a new key frame to go on (send a video reset).
    init(label: String, onFrame: @escaping (CMSampleBuffer) -> Void, onNeedKeyFrame: @escaping () -> Void) {
        self.label = label
        self.onFrame = onFrame
        self.onNeedKeyFrame = onNeedKeyFrame
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Decodes one compressed sample (from H264SampleBuilder).
    func decode(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return }
        if waitingForKeyFrame {
            guard Self.isKeyFrame(sample) else { return }
            waitingForKeyFrame = false
        }
        if session.map({ !VTDecompressionSessionCanAcceptFormatDescription($0, formatDescription: format) }) ?? true {
            replaceSession(format: format)
        }
        guard let session else {
            failed(kVTVideoDecoderMalfunctionErr)
            return
        }
        handlerStatus = noErr
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                       infoFlagsOut: nil) { [self] status, flags, image, pts, _ in
            guard status == noErr else {
                handlerStatus = status
                return
            }
            guard let image, !flags.contains(.frameDropped), let frame = makeFrame(image, pts: pts) else { return }
            onFrame(frame)
        }
        if status != noErr || handlerStatus != noErr {
            failed(status != noErr ? status : handlerStatus)
        }
    }

    private func replaceSession(format: CMVideoFormatDescription) {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        // IOSurface-backed frames go to the display without a copy.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil, imageBufferAttributes: attributes,
                                                  outputCallback: nil, decompressionSessionOut: &created)
        let size = CMVideoFormatDescriptionGetDimensions(format)
        if status == noErr, let created {
            session = created
            Log.info("[\(label)] decoder \(size.width)x\(size.height)")
        } else {
            Log.error("[\(label)] couldn't create a decoder for \(size.width)x\(size.height): \(status)")
        }
    }

    /// Drops the session and waits for a key frame, asking the device for one.
    private func failed(_ status: OSStatus) {
        Log.error("[\(label)] video decoding failed (\(status)); waiting for a key frame")
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        waitingForKeyFrame = true
        let now = ProcessInfo.processInfo.systemUptime
        if lastKeyFrameRequest.map({ now - $0 >= Self.keyFrameRequestInterval }) ?? true {
            lastKeyFrameRequest = now
            onNeedKeyFrame()
        }
    }

    private func makeFrame(_ image: CVImageBuffer, pts: CMTime) -> CMSampleBuffer? {
        if outputFormat.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) ?? true {
            var format: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                         formatDescriptionOut: &format)
            outputFormat = format
        }
        guard let outputFormat else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                              formatDescription: outputFormat, sampleTiming: &timing,
                                                              sampleBufferOut: &frame)
        guard status == noErr, let frame else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return frame
    }

    static func isKeyFrame(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]], let first = attachments.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }
}
