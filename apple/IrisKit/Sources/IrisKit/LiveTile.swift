import IrisFFI
import QuartzCore

/// The live picture of one stream of one camera, as a view takes it: the model that says what
/// to show, and the layer that the picture is drawn in.
@MainActor
public final class LiveTile: Identifiable {
    /// The camera.
    public let camera: Camera
    /// The stream of the camera that the tile plays.
    public let kind: StreamKind
    /// What the tile shows, and its start and stop.
    public let view: LiveView
    /// The layer that the picture is drawn in, which a view hosts.
    public let layer: CALayer
    /// The sound of the tile, or nothing for a tile that plays none: a tile of the grid, and
    /// a camera whose sound the daemon does not record.
    public let sound: SoundSwitch?

    /// The id of the camera.
    public nonisolated var id: String { camera.id }

    init(
        camera: Camera, kind: StreamKind, view: LiveView, layer: CALayer,
        sound: SoundSwitch? = nil
    ) {
        self.camera = camera
        self.kind = kind
        self.view = view
        self.layer = layer
        self.sound = sound
    }
}
