import CoreMedia
import Foundation

/// Converts scrcpy H.264 packets (Annex B) into CMSampleBuffers (AVCC) for
/// AVSampleBufferDisplayLayer and AVAssetWriter. Not thread-safe: one per stream.
final class H264SampleBuilder {
    private(set) var formatDescription: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?

    var dimensions: CMVideoDimensions? {
        formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) }
    }

    /// Returns nil for config packets (they only update the format) and on errors.
    func sampleBuffer(for packet: MediaPacket, displayImmediately: Bool) -> CMSampleBuffer? {
        let nalUnits = H264SampleBuilder.splitAnnexB(packet.data)
        var avcc = Data()
        var newSPS: Data?
        var newPPS: Data?
        for nal in nalUnits {
            guard let header = nal.first else { continue }
            switch header & 0x1F {
            case 7: newSPS = nal
            case 8: newPPS = nal
            case 9: continue // access unit delimiter
            default:
                var length = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
                avcc.append(nal)
            }
        }
        if newSPS != nil || newPPS != nil {
            updateFormat(sps: newSPS ?? sps, pps: newPPS ?? pps)
        }
        if packet.isConfig || avcc.isEmpty { return nil }
        guard let format = formatDescription else { return nil }
        return makeSampleBuffer(avcc: avcc, format: format, pts: packet.pts,
                                isKeyFrame: packet.isKeyFrame, displayImmediately: displayImmediately)
    }

    private func updateFormat(sps: Data?, pps: Data?) {
        guard let sps, let pps else { return }
        if sps == self.sps && pps == self.pps && formatDescription != nil { return }
        self.sps = sps
        self.pps = pps
        var format: CMFormatDescription?
        let status = sps.withUnsafeBytes { (spsBuf: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (ppsBuf: UnsafeRawBufferPointer) -> OSStatus in
                let pointers: [UnsafePointer<UInt8>] = [
                    spsBuf.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuf.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        if status == noErr, let format {
            formatDescription = format
            let d = CMVideoFormatDescriptionGetDimensions(format)
            Log.info("H.264 format \(d.width)x\(d.height)")
        } else {
            Log.error("CMVideoFormatDescriptionCreateFromH264ParameterSets failed: \(status)")
        }
    }

    private func makeSampleBuffer(avcc: Data, format: CMFormatDescription, pts: Int64,
                                  isKeyFrame: Bool, displayImmediately: Bool) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        status = avcc.withUnsafeBytes { buf in
            CMBlockBufferReplaceDataBytes(with: buf.baseAddress!, blockBuffer: blockBuffer,
                                          offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: blockBuffer,
                                           formatDescription: format, sampleCount: 1,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                           sampleBufferOut: &sample)
        guard status == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if !isKeyFrame {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if displayImmediately {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    /// Splits an Annex B byte stream into NAL units (without start codes).
    static func splitAnnexB(_ data: Data) -> [Data] {
        var units: [Data] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let n = bytes.count
            var i = 0
            var nalStart = -1
            while i + 2 < n {
                if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    if nalStart >= 0 {
                        var end = i
                        while end > nalStart && bytes[end - 1] == 0 { end -= 1 }
                        if end > nalStart { units.append(Data(bytes[nalStart..<end])) }
                    }
                    i += 3
                    nalStart = i
                } else {
                    i += 1
                }
            }
            if nalStart >= 0 && nalStart < n {
                units.append(Data(bytes[nalStart..<n]))
            } else if nalStart < 0 && n > 0 {
                // No start code: treat the whole packet as one NAL unit.
                units.append(Data(bytes[0..<n]))
            }
        }
        return units
    }
}
