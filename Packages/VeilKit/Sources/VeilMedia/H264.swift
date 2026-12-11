import CoreMedia
import Foundation

/// Turns the host's H.264 stream (AVCC frames, SPS/PPS sent as a configuration
/// frame before each keyframe, §10.2) into sample buffers for
/// `AVSampleBufferDisplayLayer`. No decoding happens here; the layer uses the
/// hardware decoder.
public final class H264SampleAssembler {
    private var format: CMVideoFormatDescription?
    public private(set) var dimensions = CMVideoDimensions(width: 0, height: 0)

    public init() {}

    /// Configuration payload: u8 NAL length size, u16 SPS length, SPS, u16 PPS length, PPS.
    @discardableResult
    public func configure(_ payload: Data) -> Bool {
        let bytes = [UInt8](payload)
        guard bytes.count > 5 else { return false }
        let nal = Int32(bytes[0])
        guard [1, 2, 4].contains(nal) else { return false }
        let spsLength = Int(bytes[1]) << 8 | Int(bytes[2])
        guard spsLength > 0, bytes.count >= 3 + spsLength + 2 else { return false }
        let sps = Array(bytes[3..<(3 + spsLength)])
        let ppsStart = 3 + spsLength
        let ppsLength = Int(bytes[ppsStart]) << 8 | Int(bytes[ppsStart + 1])
        guard ppsLength > 0, bytes.count >= ppsStart + 2 + ppsLength else { return false }
        let pps = Array(bytes[(ppsStart + 2)..<(ppsStart + 2 + ppsLength)])
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsPointer in
            pps.withUnsafeBufferPointer { ppsPointer -> OSStatus in
                guard let spsBase = spsPointer.baseAddress, let ppsBase = ppsPointer.baseAddress else { return -1 }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                                                                           parameterSetSizes: sizes, nalUnitHeaderLength: nal, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { return false }
        format = description
        dimensions = CMVideoFormatDescriptionGetDimensions(description)
        return true
    }

    public var isConfigured: Bool { format != nil }

    /// One AVCC access unit, marked for immediate display: the stream is live, not timed playback.
    public func sample(_ payload: Data, ptsMicros: Int64, isKeyframe: Bool = true) -> CMSampleBuffer? {
        guard let format, payload.count >= 4 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = payload.withUnsafeBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: baseAddress, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: ptsMicros, timescale: 1_000_000), decodeTimeStamp: .invalid)
        var size = payload.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !isKeyframe {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}
