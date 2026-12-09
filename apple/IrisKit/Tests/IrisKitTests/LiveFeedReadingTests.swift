import Foundation
import IrisFFI
import Testing

/// A picture configuration with three parameter sets and a 64 by 48 picture.
private func pictureConfiguration() -> LiveConfig {
    LiveConfig.hevc(
        parameterSets: [Data([0x01]), Data([0x02]), Data([0x03])], width: 64, height: 48)
}

/// A sound configuration with an AudioSpecificConfig, 8000 Hz, and one channel.
private func soundConfiguration() -> LiveConfig {
    LiveConfig.aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 8000, channels: 1)
}

/// The smallest sample item of a feed: one byte at offset two.
private func sample() -> LiveItem {
    .sample(
        sample: LiveSample(
            offset: 2, length: 1, decodeTime: 0, duration: 0, isSync: false, wallUs: nil))
}

/// What `FeedReading` keeps of the items of a feed.
struct LiveFeedReading {
    @Test func aReadingStartsWithNothing() {
        let reading = FeedReading()
        #expect(reading.config == nil)
        #expect(reading.samples == 0)
    }

    @Test func aConfigurationIsKept() {
        var reading = FeedReading()
        let config = pictureConfiguration()
        reading.take(.config(config: config))
        #expect(reading.config == config)
        #expect(reading.samples == 0)
    }

    @Test func aSampleAfterAConfigurationCounts() {
        var reading = FeedReading()
        reading.take(.config(config: pictureConfiguration()))
        reading.take(sample())
        #expect(reading.samples == 1)
    }

    @Test func aSecondConfigurationRestartsTheCount() {
        var reading = FeedReading()
        reading.take(.config(config: pictureConfiguration()))
        reading.take(sample())
        reading.take(sample())
        reading.take(.config(config: soundConfiguration()))
        #expect(reading.samples == 0)
    }

    @Test func aSecondConfigurationIsTheOneKept() {
        var reading = FeedReading()
        reading.take(.config(config: pictureConfiguration()))
        reading.take(sample())
        let second = soundConfiguration()
        reading.take(.config(config: second))
        reading.take(sample())
        #expect(reading.config == second)
        #expect(reading.samples == 1)
    }
}
