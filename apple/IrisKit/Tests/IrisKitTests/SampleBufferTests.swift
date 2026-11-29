import CoreMedia
import Foundation
import IrisFFI
import Testing

@testable import IrisKit

@Test func theDescriptionOfAnHevcStreamIsHevc() throws {
    #expect(try formatDescription(of: hevc).mediaSubType == .hevc)
}

/// The count of the parameter sets of `description` and the length before each NAL unit of
/// its samples.
private func hevcLayout(of description: CMFormatDescription) -> (sets: Int, nalLength: Int32) {
    var sets = 0
    var nalLength: Int32 = 0
    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
        description, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &sets, nalUnitHeaderLengthOut: &nalLength)
    return (sets, nalLength)
}

@Test func theDescriptionOfAnHevcStreamHoldsItsThreeParameterSets() throws {
    #expect(hevcLayout(of: try formatDescription(of: hevc)).sets == 3)
}

@Test func theDescriptionOfAnHevcStreamSaysNalUnitsStandBehindFourBytes() throws {
    #expect(hevcLayout(of: try formatDescription(of: hevc)).nalLength == 4)
}

@Test func theDescriptionOfAnHevcStreamHasThePictureSizeOfItsSets() throws {
    let size = try formatDescription(of: hevc).dimensions
    #expect(size.width == 64 && size.height == 64)
}

@Test func anHevcStreamWithoutParameterSetsIsRefusedWithTheStatusOfThePlatform() {
    let config = LiveConfig.hevc(parameterSets: [], width: 64, height: 64)
    #expect(throws: SampleBufferError.configuration(kCMFormatDescriptionError_InvalidParameter)) {
        try formatDescription(of: config)
    }
}

@Test func setsThatAreNoParameterSetsAreRefusedWithTheStatusOfThePlatform() {
    let sets: [[UInt8]] = [[64, 1, 0x0c], [66, 1, 0x01], [68, 1, 0xc1]]
    let config = LiveConfig.hevc(parameterSets: sets.map { Data($0) }, width: 64, height: 64)
    #expect(throws: SampleBufferError.configuration(-12714)) {
        try formatDescription(of: config)
    }
}

@Test func theDescriptionOfAnAacStreamIsAac() throws {
    #expect(try formatDescription(of: aac).mediaSubType == .mpeg4AAC)
}

@Test func theDescriptionOfAnAacStreamHasItsSamplingRate() throws {
    let basic = try #require(try formatDescription(of: aac).audioStreamBasicDescription)
    #expect(basic.mSampleRate == 64_000)
}

@Test func theDescriptionOfAnAacStreamHasItsChannels() throws {
    let basic = try #require(try formatDescription(of: aac).audioStreamBasicDescription)
    #expect(basic.mChannelsPerFrame == 1)
}

@Test func theDescriptionOfAStereoStreamHasTwoChannels() throws {
    let stereo = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x10]), sampleRate: 64_000, channels: 2)
    let basic = try #require(try formatDescription(of: stereo).audioStreamBasicDescription)
    #expect(basic.mChannelsPerFrame == 2)
}

@Test func theDescriptionOfAnAacStreamCounts1024FramesToAPacket() throws {
    let basic = try #require(try formatDescription(of: aac).audioStreamBasicDescription)
    #expect(basic.mFramesPerPacket == 1024)
}

@Test func theDescriptionOfAnAacStreamCarriesItsAudioSpecificConfig() throws {
    #expect(try formatDescription(of: aac).magicCookie == Data([0x11, 0x08]))
}

@Test func anAacStreamWithNoSamplingRateIsRefusedWithTheStatusOfThePlatform() {
    let config = LiveConfig.aac(
        audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 0, channels: 1)
    #expect(throws: SampleBufferError.configuration(kCMFormatDescriptionError_InvalidParameter)) {
        try formatDescription(of: config)
    }
}

/// A message of 300 bytes that count up from zero and wrap.
private let message = Data((0..<300).map { UInt8(truncatingIfNeeded: $0) })

/// A sample of 50 bytes at offset 100 of a message, at 9,000,003,000 ticks for 3000.
private func sample(
    offset: UInt32 = 100, length: UInt32 = 50, isSync: Bool = true
) -> LiveSample {
    LiveSample(
        offset: offset, length: length, decodeTime: 9_000_003_000, duration: 3000,
        isSync: isSync, wallUs: nil)
}

/// The sample buffer of `sample` in `data`, for the HEVC stream of these tests.
private func buffer(
    of sample: LiveSample = sample(), in data: Data = message, showing: Showing = .onArrival
) throws -> CMSampleBuffer {
    try sampleBuffer(of: sample, in: data, format: formatDescription(of: hevc), showing: showing)
}

/// The bytes that the data buffer of `buffer` holds.
private func bytes(of buffer: CMSampleBuffer) throws -> Data {
    try #require(buffer.dataBuffer).dataBytes()
}

/// The address of the first byte that the data buffer of `buffer` holds.
private func address(of buffer: CMSampleBuffer) throws -> UnsafeRawPointer? {
    var pointer: UnsafeMutablePointer<CChar>?
    CMBlockBufferGetDataPointer(
        try #require(buffer.dataBuffer), atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
        dataPointerOut: &pointer)
    return pointer.map { UnsafeRawPointer($0) }
}

/// Whether the one sample of `buffer` carries the attachment `key` as true.
private func isMarked(_ buffer: CMSampleBuffer, _ key: CFString) -> Bool {
    guard let all = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false),
        CFArrayGetCount(all) > 0
    else {
        return false
    }
    let first = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFDictionary.self)
    let value = CFDictionaryGetValue(first, Unmanaged.passUnretained(key).toOpaque())
    let yes = UnsafeRawPointer(Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    return value == yes
}

@Test func aSampleBufferHoldsTheBytesOfItsSample() throws {
    #expect(try bytes(of: buffer()) == Data(message[100..<150]))
}

@Test func aSampleBufferPointsIntoItsMessage() throws {
    let start = message.withUnsafeBytes { $0.baseAddress }
    #expect(try address(of: buffer()) == start.map { $0 + 100 })
}

@Test func aSampleInASliceOfAMessageIsPlacedFromTheStartOfTheSlice() throws {
    let slice = (Data(repeating: 0xff, count: 20) + message)[20...]
    #expect(try bytes(of: buffer(in: slice)) == Data(message[100..<150]))
}

@Test func aSampleBufferKeepsItsBytesOnceItsMessageIsGone() throws {
    func made() throws -> CMSampleBuffer {
        let passing = Data((0..<300).map { UInt8(truncatingIfNeeded: $0) })
        return try buffer(in: passing)
    }
    #expect(try bytes(of: made()) == Data(message[100..<150]))
}

@Test func aSampleBufferHoldsOneSampleOfItsLength() throws {
    let made = try buffer()
    #expect(made.numSamples == 1 && made.sampleSize(at: 0) == 50)
}

@Test func aSampleIsPresentedAtItsDecodeTime() throws {
    #expect(try buffer().presentationTimeStamp == CMTime(value: 9_000_003_000, timescale: 90_000))
}

@Test func aSampleBufferLastsTheDurationOfItsSample() throws {
    #expect(try buffer().duration == CMTime(value: 3000, timescale: 90_000))
}

@Test func aSampleBufferHasTheFormatOfItsStream() throws {
    let format = try formatDescription(of: hevc)
    let made = try sampleBuffer(of: sample(), in: message, format: format, showing: .onArrival)
    #expect(made.formatDescription == format)
}

@Test func aSyncSampleIsNotMarkedAsNoSyncSample() throws {
    #expect(try !isMarked(buffer(), kCMSampleAttachmentKey_NotSync))
}

@Test func aSampleThatIsNoSyncSampleIsMarkedSo() throws {
    let made = try buffer(of: sample(isSync: false))
    #expect(isMarked(made, kCMSampleAttachmentKey_NotSync))
}

@Test func aSampleShownOnArrivalIsMarkedForImmediateDisplay() throws {
    #expect(try isMarked(buffer(), kCMSampleAttachmentKey_DisplayImmediately))
}

@Test func aSampleShownAtATimeIsNotMarkedForImmediateDisplay() throws {
    let made = try buffer(showing: .at(runningNs: 7_540_000_000))
    #expect(!isMarked(made, kCMSampleAttachmentKey_DisplayImmediately))
}

@Test func aSampleShownAtATimeIsPresentedAtThatTime() throws {
    let made = try buffer(showing: .at(runningNs: 7_540_000_000))
    #expect(made.presentationTimeStamp == CMTime(value: 7_540_000_000, timescale: 1_000_000_000))
}

@Test func aSampleShownAtATimeLastsTheDurationOfItsSample() throws {
    let made = try buffer(showing: .at(runningNs: 7_540_000_000))
    #expect(made.duration == CMTime(value: 3000, timescale: 90_000))
}

@Test func aSampleThatEndsWithItsMessageIsTaken() throws {
    #expect(try bytes(of: buffer(of: sample(offset: 250, length: 50))) == Data(message[250...]))
}

@Test func aSampleThatEndsOneBytePastItsMessageIsRefused() {
    #expect(throws: SampleBufferError.range) {
        try buffer(of: sample(offset: 250, length: 51))
    }
}

@Test func aSampleThatStartsPastItsMessageIsRefused() {
    #expect(throws: SampleBufferError.range) {
        try buffer(of: sample(offset: 301, length: 1))
    }
}

@Test func aSampleOfNoBytesIsRefused() {
    #expect(throws: SampleBufferError.range) {
        try buffer(of: sample(offset: 100, length: 0))
    }
}

@Test func aSampleWhoseEndPassesTheRangeOfItsCountersIsRefused() {
    #expect(throws: SampleBufferError.range) {
        try buffer(of: sample(offset: .max, length: .max))
    }
}

@Test func aReadySampleKeepsTheRecordOfItsSample() throws {
    let ready = try readySample(
        sample(), in: message, format: formatDescription(of: hevc), showing: .onArrival)
    #expect(ready.sample == sample())
}
