import Foundation
import Testing

@testable import IrisKit

/// A stand-in for the controller of the platform: it records what it is asked and floats
/// when a test lets it.
@MainActor
final class FakeFloating: Floating {
    var isPossible = true
    var isActive = false
    var onChange: (@MainActor () -> Void)?
    /// What was asked, in order.
    var calls: [String] = []
    /// Whether a start floats the picture at once.
    var starts = true

    func start() {
        calls.append("start")
        if starts {
            become(active: true)
        }
    }

    func stop() {
        calls.append("stop")
        become(active: false)
    }

    /// The system floats the picture or brings it back, as a person can from its window.
    func become(active: Bool) {
        isActive = active
        onChange?()
    }

    /// The system can, or can no longer, float the picture.
    func become(possible: Bool) {
        isPossible = possible
        onChange?()
    }
}

@MainActor @Test func aViewWithoutAControllerOffersNoPictureInPicture() {
    let pip = PictureInPicture(floating: nil)
    pip.toggle()
    pip.stop()
    #expect(!pip.isOffered && !pip.isActive && !pip.isPossible)
}

@MainActor @Test func aViewWithAControllerOffersPictureInPicture() {
    #expect(PictureInPicture(floating: FakeFloating()).isOffered)
}

@MainActor @Test func pictureInPictureIsPossibleWhenThePlatformSaysSoAtTheStart() {
    #expect(PictureInPicture(floating: FakeFloating()).isPossible)
}

@MainActor @Test func aToggleFloatsThePicture() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    #expect(floating.calls == ["start"] && pip.isActive)
}

@MainActor @Test func aToggleBringsBackAPictureThatFloats() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    pip.toggle()
    #expect(floating.calls == ["start", "stop"] && !pip.isActive)
}

@MainActor @Test func aToggleAsksNothingWhileThePlatformCannotFloat() {
    let floating = FakeFloating()
    floating.isPossible = false
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    #expect(floating.calls.isEmpty && !pip.isActive && !pip.isPossible)
}

@MainActor @Test func thePictureIsNotActiveUntilThePlatformFloatsIt() {
    let floating = FakeFloating()
    floating.starts = false
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    #expect(!pip.isActive)
    floating.become(active: true)
    #expect(pip.isActive)
}

@MainActor @Test func aPictureThatAPersonBringsBackIsNoLongerActive() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    floating.become(active: false)
    #expect(!pip.isActive)
}

@MainActor @Test func whatIsPossibleFollowsThePlatform() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    floating.become(possible: false)
    #expect(!pip.isPossible)
    floating.become(possible: true)
    #expect(pip.isPossible)
}

@MainActor @Test func stoppingBringsBackAPictureThatFloats() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    pip.toggle()
    pip.stop()
    #expect(floating.calls == ["start", "stop"] && !pip.isActive)
}

@MainActor @Test func stoppingAPictureThatDoesNotFloatAsksNothing() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    pip.stop()
    #expect(floating.calls.isEmpty)
}

#if os(macOS)
    import AVFoundation

    @MainActor @Test func theLayerOfAPlayerFloatsOnAMac() {
        let made = floating(over: AVPlayerLayer(player: AVPlayer()))
        #expect(made != nil && made?.isActive == false)
    }

    @MainActor @Test func theLayerOfALiveViewFloatsOnAMac() {
        #expect(floating(over: AVSampleBufferDisplayLayer()) != nil)
    }

    @MainActor @Test func aLayerThatShowsNoPictureDoesNotFloat() {
        #expect(floating(over: CALayer()) == nil)
    }
#endif

@MainActor @Test func aViewThatOpensKeepsTheAudioForAPictureThatMayFloat() {
    let session = CountingSession()
    let pip = PictureInPicture(floating: FakeFloating(), session: session)
    pip.open()
    #expect(session.holds == 1 && session.releases == 0)
}

@MainActor @Test func aViewThatClosesLetsTheAudioGo() {
    let session = CountingSession()
    let pip = PictureInPicture(floating: FakeFloating(), session: session)
    pip.open()
    pip.close()
    #expect(session.holds == 1 && session.releases == 1)
}

@MainActor @Test func aViewThatClosesBringsBackItsPicture() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating, session: CountingSession())
    pip.open()
    pip.toggle()
    pip.close()
    #expect(floating.calls == ["start", "stop"])
}

@MainActor @Test func aViewThatIsOpenedTwiceKeepsTheAudioOnce() {
    let session = CountingSession()
    let pip = PictureInPicture(floating: FakeFloating(), session: session)
    pip.open()
    pip.open()
    pip.close()
    pip.close()
    #expect(session.holds == 1 && session.releases == 1)
}

@MainActor @Test func aViewThatOffersNoPictureInPictureKeepsNoAudio() {
    let session = CountingSession()
    let pip = PictureInPicture(floating: nil, session: session)
    pip.open()
    pip.close()
    #expect(session.holds == 0 && session.releases == 0)
}

@MainActor @Test func theOwnerOfAViewHearsWhenItsPictureFloatsOrComesBack() {
    let floating = FakeFloating()
    let pip = PictureInPicture(floating: floating)
    var heard = 0
    pip.onChange = { heard += 1 }
    floating.become(active: true)
    floating.become(active: false)
    #expect(heard == 2)
}
