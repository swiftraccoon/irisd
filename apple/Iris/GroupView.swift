import IrisFFI
import IrisKit
import SwiftUI

/// The open group: the live views of its cameras alone, under its name, with the way back
/// to all cameras. A group of a few cameras plays their main streams, in tiles wide enough
/// that two on an iPhone held upright stand one above the other, each across the screen.
/// A tap on a tile focuses its camera, and leaving that focus returns here. A button of the
/// bar arranges the group from where it is open.
struct GroupView: View {
    let grid: LiveGrid
    let group: LiveGrid.OpenGroup
    /// Opens the sheet that arranges the cameras, at the editor of this group.
    /// `CamerasView` owns the sheet, so the sheet outlives a group that an edit closes.
    let arrange: () -> Void

    #if os(macOS)
        /// The least width of a tile that plays a main stream, in a window of a Mac.
        private static let wideTile: CGFloat = 360
    #else
        /// The least width of a tile that plays a main stream. An iPhone held upright is
        /// narrower than two of them, so each stands across the screen.
        private static let wideTile: CGFloat = 300
    #endif

    /// The least width of a tile: wide for the few views of main streams, and that of a
    /// tile of the grid for more.
    private var tileWidth: CGFloat {
        group.stream == .main ? Self.wideTile : CamerasView.tileWidth
    }

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 8)], spacing: 8
            ) {
                ForEach(group.tiles) { tile in
                    TileView(grid: grid, tile: tile, group: group.id)
                }
            }
            .padding(8)
        }
        .navigationTitle(group.name)
        .titleInTheBar()
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    grid.leaveGroup()
                } label: {
                    WayBackLabel(title: "Cameras")
                }
            }
            if grid.hasSound {
                ToolbarItem {
                    SoundForAllButton(grid: grid)
                }
            }
            ToolbarItem {
                Button("Arrange", systemImage: "arrow.up.arrow.down", action: arrange)
                    .help("Arrange this group")
            }
        }
    }
}

/// The row of buttons over the tiles of the grid, one for each group that shows a camera,
/// with its name and the count of its cameras. A tap opens the group. The row scrolls
/// sideways when the groups are wider than the screen.
struct GroupButtons: View {
    let grid: LiveGrid

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(grid.openable) { group in
                    Button {
                        grid.openGroup(group.id)
                    } label: {
                        HStack(spacing: 6) {
                            Text(group.name)
                            Text("\(group.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("\(group.name), \(cameraCount(group.count))")
                    .accessibilityHint("Shows the cameras of the group")
                }
            }
            .padding(.horizontal, 8)
        }
        .scrollIndicators(.hidden)
    }
}

/// The button of the sound of all that is shown: the views of the open group, or the tiles
/// of the grid. One tap silences them, so the button turns every sound off while any is on.
struct SoundForAllButton: View {
    let grid: LiveGrid

    var body: some View {
        Button(
            grid.isAnySoundOn ? "Sound Off for All" : "Sound On for All",
            systemImage: grid.isAnySoundOn ? "speaker.wave.2.fill" : "speaker.slash"
        ) {
            grid.toggleEverySound()
        }
        .help(grid.isAnySoundOn ? "Sound Off for All" : "Sound On for All")
    }
}
