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

/// One tile of the grid: the sub stream of a camera, under its name. A tile tells the grid
/// when it comes on screen and when it leaves, and a tap focuses its camera.
struct TileView: View {
    let grid: LiveGrid
    let tile: LiveTile

    /// The words over the picture: why a tile past the cap shows none, or the state of the
    /// view.
    private var caption: String? {
        if grid.isOverTheCap(tile.id) {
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
                    HStack(spacing: 4) {
                        Text(tile.camera.name)
                        if tile.camera.hasAudio {
                            Image(systemName: "speaker.wave.2")
                                .accessibilityLabel("Has sound")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.5))
                }
        }
        .buttonStyle(.plain)
        .onAppear { grid.appeared(tile.id) }
        .onDisappear { grid.disappeared(tile.id) }
    }
}

/// The focused camera: its main stream, alone, with the way back to the grid and the way to
/// its recordings. A camera with sound has a button that turns the sound on and off.
struct FocusView: View {
    let grid: LiveGrid
    let tile: LiveTile
    /// Asks the daemon to remove a camera, and gives the refusal of a removal that failed.
    let remove: (Camera) async -> Refusal?

    /// Whether the question before a removal is open.
    @State private var confirming = false
    /// The refusal of the last removal, while it is shown.
    @State private var refusal: Refusal?

    var body: some View {
        PictureView(tile: tile, caption: tile.view.phase.caption)
            .navigationTitle(tile.camera.name)
            .titleInTheBar()
            .confirmationDialog(
                "Remove \(tile.camera.name)?", isPresented: $confirming,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    Task { refusal = await remove(tile.camera) }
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
                    Button("Cameras", systemImage: "chevron.backward") {
                        grid.unfocus()
                    }
                }
                ToolbarItem {
                    Button("Recordings", systemImage: "clock.arrow.circlepath") {
                        grid.openRecordings(of: tile.id)
                    }
                }
                if tile.pictureInPicture.isOffered {
                    ToolbarItem {
                        PictureInPictureButton(pictureInPicture: tile.pictureInPicture)
                    }
                }
                // A camera of the configuration file is not removed through the API.
                if tile.camera.provisioned {
                    ToolbarItem {
                        Button("Remove Camera", systemImage: "trash", role: .destructive) {
                            confirming = true
                        }
                    }
                }
                if let sound = tile.sound {
                    ToolbarItem {
                        Button(
                            sound.isOn ? "Sound Off" : "Sound On",
                            systemImage: sound.isOn ? "speaker.wave.2.fill" : "speaker.slash"
                        ) {
                            sound.toggle()
                        }
                        .disabled(sound.hasNoFeed)
                    }
                }
            }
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
        .disabled(!pictureInPicture.isActive && !pictureInPicture.isPossible)
    }
}
