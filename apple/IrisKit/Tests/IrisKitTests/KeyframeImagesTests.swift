import Foundation
import Testing

@testable import IrisKit

/// How many files of the image maker the temporary directory holds.
private func files() -> Int {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []
    return names.filter { $0.hasPrefix(KeyframeImages.prefix) }.count
}

/// The tests of the image maker run one after the other, since two of them count its files.
/// The tree holds no frame of a camera, so their movie is a synthetic one.
/// `docs/research/15-apple-clients.md` §3.12 records images made from the keyframes of a
/// daemon.
@Suite(.serialized) struct KeyframeImagesTests {
    @Test func aMovieOfOneFrameMakesAnImageNoWiderThanTheSide() async {
        let image = await KeyframeImages().image(from: MovieFixture.oneFrame)
        #expect(image.map { [$0.width, $0.height] } == [320, 180])
    }

    @Test func bytesThatAreNoMovieMakeNoImage() async {
        #expect(await KeyframeImages().image(from: Data("<html>".utf8)) == nil)
    }

    @Test func theFileOfAKeyframeThatMadeAnImageIsRemoved() async {
        let before = files()
        _ = await KeyframeImages().image(from: MovieFixture.oneFrame)
        #expect(files() == before)
    }

    @Test func theFileOfBytesThatMadeNoImageIsRemoved() async {
        let before = files()
        _ = await KeyframeImages().image(from: Data("<html>".utf8))
        #expect(files() == before)
    }
}
