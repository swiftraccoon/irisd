import AVFoundation
import CoreGraphics
import Foundation

/// The image maker of the platform (`docs/research/15-apple-clients.md` §3.12). A keyframe
/// answer opens once it is a file (§3.2), so the keyframe is written to a file of the
/// temporary directory, read by `AVAssetImageGenerator`, and removed.
struct KeyframeImages: ImageMaking {
    /// The most pixels across or down of an image: a strip of twelve is narrower.
    static let side: CGFloat = 320
    /// What the name of each file starts with.
    static let prefix = "iris-keyframe-"

    func image(from keyframe: Data) async -> CGImage? {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.prefix)\(UUID().uuidString).mp4")
        // A file that stays is in the temporary directory and is read by nothing else.
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try keyframe.write(to: file)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: Self.side, height: Self.side)
            // The file holds one frame, and it is the frame wanted wherever it starts.
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            return try await generator.image(at: .zero).image
        } catch {
            return nil
        }
    }
}
