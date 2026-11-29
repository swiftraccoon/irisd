import CoreMedia
import IrisFFI

/// Why the platform made no buffer for a configuration or for a sample.
enum SampleBufferError: Error, Equatable {
    /// The platform refused the configuration of a stream, with its status.
    case configuration(OSStatus)
    /// The range of a sample is empty or does not lie inside its message.
    case range
    /// The platform refused the sample, with its status.
    case sample(OSStatus)
}

/// When the platform shows a sample.
enum Showing: Sendable, Equatable {
    /// As soon as it is decoded: a view without sound shows each frame on arrival
    /// (`docs/research/15-apple-clients.md` §4).
    case onArrival
    /// At a running time in nanoseconds on the clock of a render synchronizer, as a view
    /// with sound places it.
    case at(runningNs: Int64)
}

/// One sample ready for a receiver, with the record it was made from.
struct ReadySample: Sendable {
    /// The buffer that a receiver takes.
    let buffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    /// The sample of the live decoder that the buffer holds.
    let sample: LiveSample
}

/// Sets `key` to true on the one sample of `buffer`.
private func mark(_ buffer: CMSampleBuffer, _ key: CFString) {
    guard let all = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
        CFArrayGetCount(all) > 0
    else {
        return
    }
    let first = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
    CFDictionarySetValue(
        first, Unmanaged.passUnretained(key).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
}

/// The block buffer of `length` bytes at `offset` of `message`, over the bytes of the message.
/// The buffer holds the message, bridged to `NSData`, until it is freed. The bridge keeps the
/// bytes of a message where they lie, unless the message is a few bytes that the value holds
/// inline, as no message of a feed is.
private func blockBuffer(
    over message: Data, offset: Int, length: Int
) throws(SampleBufferError) -> CMBlockBuffer {
    let held = message as NSData
    let retained = Unmanaged.passRetained(held)
    var source = CMBlockBufferCustomBlockSource(
        version: kCMBlockBufferCustomBlockSourceVersion, AllocateBlock: nil,
        FreeBlock: { refcon, _, _ in
            if let refcon {
                Unmanaged<NSData>.fromOpaque(refcon).release()
            }
        }, refCon: retained.toOpaque())
    var made: CMBlockBuffer?
    let status = CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: UnsafeMutableRawPointer(mutating: held.bytes),
        blockLength: held.length, blockAllocator: kCFAllocatorNull, customBlockSource: &source,
        offsetToData: offset, dataLength: length, flags: 0, blockBufferOut: &made)
    guard status == noErr, let made else {
        // No block buffer took the message, so nothing will free it.
        retained.release()
        throw .sample(status)
    }
    return made
}

/// The sample buffer of `sample`, a sample that the live decoder placed in `message`, for a
/// stream of `format`. It holds the one sample over its range of the message, with no copy of
/// the bytes. A sample that is no sync sample is marked so.
///
/// A sample shown on arrival is marked for immediate display, and is presented at its decode
/// time, in the timescale of the binding: a feed shows no frame out of its decode order. A
/// sample shown at a running time is presented at that time, in nanoseconds.
///
/// - Throws: `SampleBufferError.range` when the sample is empty or does not lie inside
///   `message`, which the live decoder never gives; `SampleBufferError.sample` with the status
///   of the platform when it refuses the sample.
func sampleBuffer(
    of sample: LiveSample, in message: Data, format: CMFormatDescription, showing: Showing
) throws(SampleBufferError) -> CMSampleBuffer {
    let offset = Int(sample.offset)
    let length = Int(sample.length)
    guard length > 0, length <= message.count - offset else {
        throw .range
    }
    let data = try blockBuffer(over: message, offset: offset, length: length)
    let scale = CMTimeScale(clamping: mediaTimescale())
    let shownAt =
        switch showing {
        case .onArrival: CMTime(value: sample.decodeTime, timescale: scale)
        case .at(let runningNs): CMTime(value: runningNs, timescale: 1_000_000_000)
        }
    let timing = CMSampleTimingInfo(
        duration: CMTime(value: sample.duration, timescale: scale),
        presentationTimeStamp: shownAt, decodeTimeStamp: .invalid)
    let buffer: CMSampleBuffer
    do {
        buffer = try CMSampleBuffer(
            dataBuffer: data, formatDescription: format, numSamples: 1, sampleTimings: [timing],
            sampleSizes: [length])
    } catch {
        throw .sample(OSStatus(truncatingIfNeeded: (error as NSError).code))
    }
    if !sample.isSync {
        mark(buffer, kCMSampleAttachmentKey_NotSync)
    }
    if showing == .onArrival {
        mark(buffer, kCMSampleAttachmentKey_DisplayImmediately)
    }
    return buffer
}

/// The ready sample of `sample` in `message`: its sample buffer, as a receiver takes it.
///
/// - Throws: what `sampleBuffer(of:in:format:showing:)` throws.
func readySample(
    _ sample: LiveSample, in message: Data, format: CMFormatDescription, showing: Showing
) throws(SampleBufferError) -> ReadySample {
    let buffer = try sampleBuffer(of: sample, in: message, format: format, showing: showing)
    return ReadySample(buffer: CMReadySampleBuffer(unsafeBuffer: buffer), sample: sample)
}

/// The AAC frames in one packet of a stream: 1024, as AAC-LC codes them.
private let aacFramesPerPacket: UInt32 = 1024

/// The format description that a decoder of the platform is configured with for `config`, the
/// configuration of an init segment.
///
/// For an HEVC stream it is made from the parameter sets, for samples whose NAL units stand
/// behind lengths of four bytes, as the daemon writes them. The platform reads the size of
/// the picture from the sets, and not from the configuration. For an AAC stream it is made
/// from the sampling rate and the channels, with the `AudioSpecificConfig` as its magic
/// cookie.
///
/// - Throws: `SampleBufferError.configuration` with the status of the platform when it
///   refuses the configuration: an HEVC stream without a sequence parameter set, sets that
///   are none, or an AAC stream with no sampling rate.
func formatDescription(of config: LiveConfig) throws(SampleBufferError) -> CMFormatDescription {
    switch config {
    case .hevc(let parameterSets, _, _):
        do {
            return try CMVideoFormatDescription(
                hevcParameterSets: parameterSets, nalUnitHeaderLength: 4)
        } catch {
            throw .configuration(OSStatus(truncatingIfNeeded: (error as NSError).code))
        }
    case .aac(let audioSpecificConfig, let sampleRate, let channels):
        var basic = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: aacFramesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var made: CMAudioFormatDescription?
        let status = audioSpecificConfig.withUnsafeBytes { cookie in
            CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &basic, layoutSize: 0, layout: nil,
                magicCookieSize: cookie.count, magicCookie: cookie.baseAddress, extensions: nil,
                formatDescriptionOut: &made)
        }
        guard status == noErr, let made else {
            throw .configuration(status)
        }
        return made
    }
}
