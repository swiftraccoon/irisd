import Foundation
import Observation

/// Picture in Picture of the platform over one layer, behind a protocol, so that the tests
/// of the model run without a window of the system.
@MainActor
protocol Floating: AnyObject {
    /// Whether the system can start Picture in Picture.
    var isPossible: Bool { get }
    /// Whether the picture floats.
    var isActive: Bool { get }
    /// Asks the system to float the picture.
    func start()
    /// Asks the system to bring the picture back.
    func stop()
    /// What the platform calls when either of the two answers changes.
    var onChange: (@MainActor () -> Void)? { get set }
}

/// Picture in Picture of one view: whether the picture floats over the other windows, and
/// the button that floats it or brings it back (`docs/research/15-apple-clients.md` §3.14).
@MainActor @Observable
public final class PictureInPicture {
    /// Whether the picture floats.
    public private(set) var isActive = false
    /// Whether the system can float the picture.
    public private(set) var isPossible = false
    /// Whether the platform offers Picture in Picture for this view at all.
    public var isOffered: Bool { floating != nil }

    /// What the owner of the view does when the picture floats or comes back.
    var onChange: (@MainActor () -> Void)?

    private let floating: (any Floating)?
    private let session: (any AudioSession)?

    /// Makes the Picture in Picture of the view that `floating` floats. With none, the view
    /// offers no Picture in Picture. A view whose player does not hold the audio of the
    /// device itself gives the `session` that it keeps while it is open.
    init(floating: (any Floating)?, session: (any AudioSession)? = nil) {
        self.floating = floating
        self.session = session
        read()
        floating?.onChange = { [weak self] in self?.read() }
    }

    /// Reads what the platform says, and tells the owner of the view.
    private func read() {
        isActive = floating?.isActive ?? false
        isPossible = floating?.isPossible ?? false
        onChange?()
    }

    /// Floats the picture when the system can, or brings back one that floats. The picture
    /// is active once the platform says so.
    public func toggle() {
        if isActive {
            floating?.stop()
        } else if isPossible {
            floating?.start()
        }
    }

    /// Whether the view is open, and keeps the audio.
    private(set) var isOpen = false

    /// The view is shown: the audio of the device is kept for a picture that may float. A
    /// view that offers no Picture in Picture keeps none.
    public func open() {
        guard isOffered, !isOpen else {
            return
        }
        isOpen = true
        session?.hold()
    }

    /// The view goes: its picture comes back, and the audio is let go.
    public func close() {
        stop()
        guard isOpen else {
            return
        }
        isOpen = false
        session?.release()
    }

    /// Brings back a picture that floats, as the view it belongs to stops.
    public func stop() {
        if isActive {
            floating?.stop()
        }
    }
}
