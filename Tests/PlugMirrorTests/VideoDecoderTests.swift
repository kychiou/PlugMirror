import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import PlugMirror

/// The mirroring decoder, fed real H.264 from VideoToolbox's encoder.
@Suite struct VideoDecoderTests {
    final class Output: @unchecked Sendable {
        var frames: [CMSampleBuffer] = []
        var keyFrameRequests = 0
    }

    func makeDecoder() -> (VideoDecoder, Output) {
        let output = Output()
        let decoder = VideoDecoder(label: "test",
                                   onFrame: { output.frames.append($0) },
                                   onNeedKeyFrame: { output.keyFrameRequests += 1 })
        return (decoder, output)
    }

    @Test func decodesEveryFrameForImmediateDisplay() throws {
        let samples = try H264Encoder.encode(width: 320, height: 240, count: 10)
        #expect(VideoDecoder.isKeyFrame(samples[0]))
        #expect(!VideoDecoder.isKeyFrame(samples[1]))
        let (decoder, output) = makeDecoder()
        for s in samples { decoder.decode(s) }

        #expect(output.frames.count == 10)
        #expect(output.keyFrameRequests == 0)
        for (frame, sample) in zip(output.frames, samples) {
            let image = try #require(CMSampleBufferGetImageBuffer(frame))
            #expect(CVPixelBufferGetWidth(image) == 320 && CVPixelBufferGetHeight(image) == 240)
            #expect(CMSampleBufferGetPresentationTimeStamp(frame) == CMSampleBufferGetPresentationTimeStamp(sample))
            let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false)
                as? [[CFString: Any]])
            #expect(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
        }
    }

    @Test func skipsFramesBeforeTheFirstKeyFrame() throws {
        let samples = try H264Encoder.encode(width: 320, height: 240, count: 5)
        let (decoder, output) = makeDecoder()
        for s in samples.dropFirst() { decoder.decode(s) }
        #expect(output.frames.isEmpty)
        decoder.decode(samples[0])
        #expect(output.frames.count == 1)
        #expect(output.keyFrameRequests == 0)
    }

    @Test func followsASizeChange() throws {
        let landscape = try H264Encoder.encode(width: 320, height: 240, count: 3)
        let portrait = try H264Encoder.encode(width: 240, height: 320, count: 3)
        let (decoder, output) = makeDecoder()
        for s in landscape + portrait { decoder.decode(s) }

        let widths = output.frames.compactMap { CMSampleBufferGetImageBuffer($0).map(CVPixelBufferGetWidth) }
        #expect(widths == [320, 320, 320, 240, 240, 240])
    }

    @Test func asksForAKeyFrameAfterAnErrorAndResumesWithIt() throws {
        let samples = try H264Encoder.encode(width: 320, height: 240, count: 4)
        let format = try #require(CMSampleBufferGetFormatDescription(samples[0]))
        let broken = try H264Encoder.brokenKeyFrame(format: format)
        let (decoder, output) = makeDecoder()

        decoder.decode(samples[0])
        decoder.decode(broken)
        #expect(output.keyFrameRequests == 1)
        // Frames that depend on what came before can't be decoded until the next key frame.
        for s in samples[1...] { decoder.decode(s) }
        #expect(output.frames.count == 1)

        decoder.decode(samples[0])
        #expect(output.frames.count == 2)
        // Another error right after: no second request within the interval.
        decoder.decode(broken)
        #expect(output.keyFrameRequests == 1)
    }
}

/// Makes H.264 samples like the ones H264SampleBuilder builds from scrcpy packets.
enum H264Encoder {
    final class Collected: @unchecked Sendable {
        let lock = NSLock()
        var samples: [CMSampleBuffer] = []
    }

    struct Failure: Error { let status: OSStatus }

    /// `count` frames of a changing gradient, the first a key frame, the rest depending on earlier ones.
    static func encode(width: Int, height: Int, count: Int) throws -> [CMSampleBuffer] {
        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let session = created else { throw Failure(status: status) }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1000 as CFNumber)

        let collected = Collected()
        for i in 0..<count {
            let image = try gradient(width: width, height: height, shift: i * 8)
            let pts = CMTime(value: Int64(i) * 16_667, timescale: 1_000_000)
            let properties = i == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
            status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: properties,
                                                     infoFlagsOut: nil) { _, _, sample in
                guard let sample else { return }
                collected.lock.lock()
                collected.samples.append(sample)
                collected.lock.unlock()
            }
            guard status == noErr else { throw Failure(status: status) }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let samples = collected.samples.sorted {
            CMSampleBufferGetPresentationTimeStamp($0) < CMSampleBufferGetPresentationTimeStamp($1)
        }
        guard samples.count == count else { throw Failure(status: -1) }
        return samples
    }

    /// A key frame whose NAL unit claims more bytes than the sample holds.
    static func brokenKeyFrame(format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        let bytes: [UInt8] = [0x00, 0x00, 0x10, 0x00, 0x65, 0x88, 0x84, 0x00, 0x21, 0xFF, 0x00, 0x13]
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw Failure(status: status) }
        status = CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block, offsetIntoDestination: 0,
                                               dataLength: bytes.count)
        guard status == noErr else { throw Failure(status: status) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: 1, timescale: 1),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                           formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                           sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                           sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw Failure(status: status) }
        return sample
    }

    private static func gradient(width: Int, height: Int, shift: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else { throw Failure(status: status) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * rowBytes + x * 4
                p[0] = UInt8((x + shift) & 0xFF)
                p[1] = UInt8((y + shift) & 0xFF)
                p[2] = UInt8((x + y) & 0xFF)
                p[3] = 0xFF
            }
        }
        return buffer
    }
}
