import IrisFFI
import IrisKit
import SwiftUI

/// The picture of a live view on black, with the caption of its state over it.
struct PictureView: View {
    let tile: LiveTile
    /// The words over the picture, or nothing.
    let caption: String?

    var body: some View {
        ZStack {
            Color.black
            PictureLayer(layer: tile.layer)
            if let caption {
                Text(caption)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(8)
            }
        }
    }
}

/// One tile: a stream of a camera, under its name. It is a tile of the grid, on the sub
/// stream, or the view of a camera in an open group. A tile tells the grid when it comes on
/// screen and when it leaves, and a tap focuses its camera. A camera with sound has a
/// button in the corner of its tile that turns the sound on and off.
struct TileView: View {
    let grid: LiveGrid
    let tile: LiveTile
    /// The open group that the tile is a view of, or nothing for a tile of the grid.
    var group: UUID?

    /// The words over the picture: why a tile past the cap shows none, or the state of the
    /// view.
    private var caption: String? {
        if grid.isOverTheCap(tile.id, in: group) {
            return "Not playing: \(LiveGrid.cap) cameras play at once."
        }
        return tile.view.phase.caption
    }

    var body: some View {
        Button {
            grid.focus(tile.id)
        } label: {
            PictureView(tile: tile, caption: caption)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .bottomLeading) {
                    Text(tile.camera.name)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.5))
                        // The name ends before the button of the sound.
                        .padding(.trailing, tile.sound == nil ? 0 : touchSide)
                }
        }
        .buttonStyle(.plain)
        // The button lies over the tile and not inside it, so its tap does not focus.
        .overlay(alignment: .bottomTrailing) {
            if let sound = tile.sound {
                TileSoundButton(sound: sound, name: tile.camera.name)
            }
        }
        .onAppear { grid.appeared(tile.id, in: group) }
        .onDisappear { grid.disappeared(tile.id, in: group) }
    }
}

extension SoundSwitch.Standing {
    /// The name of the picture of a button of the sound, for a sound that stands so.
    var picture: String {
        switch self {
        case .off, .noFeed: "speaker.slash"
        case .waiting: "speaker"
        case .playing: "speaker.wave.2.fill"
        case .failing: "speaker.badge.exclamationmark"
        }
    }

    /// How the sound stands, in words: what a button of the sound says beside what a tap
    /// does.
    var words: String {
        switch self {
        case .off: "The sound is off."
        case .waiting: "The sound is connecting."
        case .playing: "The sound is playing."
        case .failing: "The sound is not playing. It failed and is tried again."
        case .noFeed: "This camera sends no sound."
        }
    }
}

/// The button in the corner of a tile that turns the sound of its camera on and off. Its
/// picture says how the sound stands: off, on and waiting, playing, or failing. The picture
/// of a camera that sends no sound is faint.
///
/// The button is never disabled. It lies over the tile, and a tap that it did not take
/// could reach the tile and focus the camera. A sound without a feed stays off when it is
/// tapped.
struct TileSoundButton: View {
    let sound: SoundSwitch
    /// The name of the camera, which the label of the button says.
    let name: String

    /// What a tap does, in words.
    private var label: String {
        sound.isOn ? "Turn off the sound of \(name)" : "Turn on the sound of \(name)"
    }

    var body: some View {
        Button {
            sound.toggle()
        } label: {
            Image(systemName: sound.standing.picture)
                .font(.caption)
                .foregroundStyle(.white)
                .opacity(sound.standing == .noFeed ? 0.5 : 1)
                .frame(width: 28, height: 22)
                .background(.black.opacity(0.5), in: .rect(cornerRadius: 4))
                // The square that takes the tap, on a Mac as on an iPhone.
                .frame(width: touchSide, height: touchSide, alignment: .bottomTrailing)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(sound.standing.words)
        .help("\(label). \(sound.standing.words)")
    }
}

/// The focused camera: its main stream, alone, with the way back to the grid, or to the
/// group that is open, and the way to its recordings. A camera with sound has a button that
/// turns the sound on and off, and says how the sound stands as the button of a tile does.
struct FocusView: View {
    let grid: LiveGrid
    let tile: LiveTile
    /// Asks the daemon to remove a camera, and gives the refusal of a removal that failed.
    let remove: (Camera) async -> Refusal?

    /// Whether the question before a removal is open.
    @State private var confirming = false
    /// The refusal of the last removal, while it is shown.
    @State private var refusal: Refusal?
    /// Whether a removal waits for its answer and for the list that follows it. The view of
    /// the camera stays for that long, and its button asks for no second removal.
    @State private var removing = false

    var body: some View {
        PictureView(tile: tile, caption: tile.view.phase.caption)
            .navigationTitle(tile.camera.name)
            .titleInTheBar()
            .confirmationDialog(
                "Remove \(tile.camera.name)?", isPresented: $confirming,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    removing = true
                    Task {
                        refusal = await remove(tile.camera)
                        removing = false
                    }
                }
            } message: {
                Text(
                    "The daemon stops recording \(tile.camera.name) (\(tile.camera.id)) and "
                        + "forgets it. Its recordings stay.")
            }
            .alert(
                "The camera was not removed",
                isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } }),
                presenting: refusal
            ) { _ in
                Button("OK") {}
            } message: { refusal in
                Text("\(refusal.message) \(refusal.advice)")
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        grid.unfocus()
                    } label: {
                        WayBackLabel(title: grid.group?.name ?? "Cameras")
                    }
                }
                ToolbarItem {
                    Button("Recordings", systemImage: "clock.arrow.circlepath") {
                        grid.openRecordings(of: tile.id)
                    }
                    .help("Recordings")
                }
                if tile.pictureInPicture.isOffered {
                    ToolbarItem {
                        PictureInPictureButton(pictureInPicture: tile.pictureInPicture)
                    }
                }
                // A camera of the configuration file is not removed through the API.
                if tile.camera.isRemovable {
                    ToolbarItem {
                        Button("Remove Camera", systemImage: "trash", role: .destructive) {
                            confirming = true
                        }
                        .disabled(removing)
                        .help("Remove Camera")
                    }
                }
                if let sound = tile.sound {
                    ToolbarItem {
                        FocusSoundButton(sound: sound)
                    }
                }
            }
    }
}

/// The button in the bar of the focused view that turns the sound of its camera on and
/// off. Its picture and its words say how the sound stands, as those of the button of a
/// tile do. Nothing lies under it, so it is disabled for a camera that sends no sound.
struct FocusSoundButton: View {
    let sound: SoundSwitch

    /// What a tap does, in words.
    private var label: String {
        sound.isOn ? "Sound Off" : "Sound On"
    }

    var body: some View {
        Button(label, systemImage: sound.standing.picture) {
            sound.toggle()
        }
        .disabled(sound.hasNoFeed)
        // A bar passes on no value of a button, so the label says how the sound stands.
        .accessibilityLabel("\(label). \(sound.standing.words)")
        .help("\(label). \(sound.standing.words)")
    }
}

/// The label of a way back in a bar: a chevron beside the name of where the way leads. A bar
/// of an iPhone draws the picture of a label alone, so the two stand side by side as one
/// view. A long name is cut, and leaves the bar room for its title and its buttons.
struct WayBackLabel: View {
    /// The name of where the way leads.
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.backward")
                .accessibilityHidden(true)
            Text(title)
                .lineLimit(1)
        }
        .frame(maxWidth: 120, alignment: .leading)
    }
}

/// The button that floats a picture over the other windows, or brings back one that
/// floats. A view shows it where the platform offers Picture in Picture.
struct PictureInPictureButton: View {
    let pictureInPicture: PictureInPicture

    var body: some View {
        Button(
            pictureInPicture.isActive ? "Bring Back" : "Picture in Picture",
            systemImage: pictureInPicture.isActive ? "pip.exit" : "pip.enter"
        ) {
            pictureInPicture.toggle()
        }
        .help(pictureInPicture.isActive ? "Bring Back" : "Picture in Picture")
        .disabled(!pictureInPicture.isActive && !pictureInPicture.isPossible)
    }
}
