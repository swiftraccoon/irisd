import Foundation
import IrisFFI
import Testing

/// The configuration a feed of a kind needs, and the note of what an init segment configured.
struct LiveFeedConfiguration {
    @Test func aPictureConfigurationWithThreeSetsSuitsTheMainStream() {
        #expect(configurationFault(of: pictureConfiguration(), for: .main) == nil)
    }

    @Test func aPictureConfigurationWithThreeSetsSuitsTheSubStream() {
        #expect(configurationFault(of: pictureConfiguration(), for: .sub) == nil)
    }

    @Test func aPictureConfigurationWithFewerThanThreeSetsIsAFault() {
        let config = LiveConfig.hevc(
            parameterSets: [Data([0x01]), Data([0x02])], width: 64, height: 48)
        #expect(configurationFault(of: config, for: .main) == "fewer than three parameter sets")
    }

    @Test func aPictureConfigurationWithAnEmptySetIsAFault() {
        let config = LiveConfig.hevc(
            parameterSets: [Data([0x01]), Data(), Data([0x03])], width: 64, height: 48)
        #expect(configurationFault(of: config, for: .main) == "an empty parameter set")
    }

    @Test func aPictureConfigurationOfNoSizeIsAFault() {
        let config = LiveConfig.hevc(
            parameterSets: [Data([0x01]), Data([0x02]), Data([0x03])], width: 0, height: 48)
        #expect(configurationFault(of: config, for: .main) == "a picture of no size")
    }

    @Test func aSoundConfigurationSuitsTheSound() {
        #expect(configurationFault(of: soundConfiguration(), for: .audio) == nil)
    }

    @Test func aSoundConfigurationWithoutAnAudioSpecificConfigIsAFault() {
        let config = LiveConfig.aac(audioSpecificConfig: Data(), sampleRate: 8000, channels: 1)
        #expect(configurationFault(of: config, for: .audio) == "no AudioSpecificConfig")
    }

    @Test func aSoundConfigurationWithoutASampleRateIsAFault() {
        let config = LiveConfig.aac(
            audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 0, channels: 1)
        #expect(configurationFault(of: config, for: .audio) == "no sample rate")
    }

    @Test func aSoundConfigurationWithoutAChannelIsAFault() {
        let config = LiveConfig.aac(
            audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 8000, channels: 0)
        #expect(configurationFault(of: config, for: .audio) == "no channel")
    }

    @Test func aSoundConfigurationIsAFaultForTheMainStream() {
        #expect(
            configurationFault(of: soundConfiguration(), for: .main)
                == "sound where a picture was asked for")
    }

    @Test func aPictureConfigurationIsAFaultForTheSound() {
        #expect(
            configurationFault(of: pictureConfiguration(), for: .audio)
                == "a picture where sound was asked for")
    }

    @Test func theNoteOfAPictureFeedNamesTheKindSizeWithItsSetCount() {
        #expect(
            feedNote(of: .main, with: pictureConfiguration())
                == "feed: main HEVC 64x48, 3 parameter sets")
    }

    @Test func theNoteOfASoundFeedNamesTheKindRateWithItsChannels() {
        #expect(
            feedNote(of: .audio, with: soundConfiguration())
                == "feed: sound AAC 8000 Hz, 1 channels")
    }
}

/// A picture configuration with three parameter sets and a 64 by 48 picture.
private func pictureConfiguration() -> LiveConfig {
    LiveConfig.hevc(
        parameterSets: [Data([0x01]), Data([0x02]), Data([0x03])], width: 64, height: 48)
}

/// A sound configuration with an AudioSpecificConfig, 8000 Hz, and one channel.
private func soundConfiguration() -> LiveConfig {
    LiveConfig.aac(audioSpecificConfig: Data([0x11, 0x08]), sampleRate: 8000, channels: 1)
}
