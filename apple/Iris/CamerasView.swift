import IrisKit
import SwiftUI

/// The views of the cameras the daemon listed: the grid of tiles, the cameras of one group,
/// the one camera that is focused, or the recordings of a camera.
///
/// The sheet that arranges the cameras hangs on the stack that holds these views, and not
/// on one of them. So it stays open, and closes by its buttons alone, when an edit made in
/// it empties or removes the open group and the grid of tiles takes the place of the group.
///
/// A refresh leaves these views as they are. While one is under way, the grid of tiles
/// shows a small spinner at its top, and the sheet that adds a camera closes as one starts.
/// A refresh that lists other cameras hands the view another grid, which took over what
/// the grid before it showed: the views stay, and so does a sheet that is open.
///
/// A sheet of an iPhone hides the tiles, and the view tells the grid of it, so that no tile
/// runs unseen under a sheet.
struct CamerasView: View {
    let connection: Connection
    let grid: LiveGrid

    /// The search for cameras on the network, while the sheet that adds a camera is open.
    @State private var discovery: Discovery?
    /// The sheet that arranges the cameras, while it is open.
    @State private var arranging: Arranging?

    #if os(macOS)
        /// The least width of a tile of the grid: a window of a Mac shows a few side by
        /// side.
        static let tileWidth: CGFloat = 280
    #else
        /// The least width of a tile of the grid: an iPhone held upright shows two side by
        /// side.
        static let tileWidth: CGFloat = 160
    #endif

    #if os(iOS)
        /// Whether a sheet hides the views of the cameras: one of the two sheets is open,
        /// on an iPhone, where a sheet lies over the whole screen.
        private var isUnderASheet: Bool {
            UIDevice.current.userInterfaceIdiom == .phone
                && (arranging != nil || discovery != nil)
        }
    #endif

    var body: some View {
        NavigationStack {
            if let playback = grid.playback {
                PlaybackView(grid: grid, playback: playback)
            } else if let focused = grid.focused {
                FocusView(grid: grid, tile: focused) { camera in
                    await connection.remove(camera)
                }
            } else if let group = grid.group {
                GroupView(grid: grid, group: group) {
                    arranging = Arranging(group: group.id)
                }
            } else {
                tiles
            }
        }
        .sheet(item: $arranging) { opening in
            ArrangeView(grid: grid, opening: opening.group) {
                arranging = nil
            }
        }
        #if os(iOS)
            // A view under a sheet is not told that it left the screen, so the grid is
            // told of the sheet, and stops the tiles and the sounds that it hides. A sheet
            // of a Mac, as one of an iPad, leaves the tiles around it in sight, and the
            // grid is told of none there.
            .onChange(of: isUnderASheet) { _, covered in
                grid.sheet(covers: covered)
            }
        #endif
    }

    /// The grid of tiles, under the buttons of the groups, with the bar that arranges the
    /// cameras, adds one, refreshes, and signs out.
    private var tiles: some View {
        ScrollView {
            if connection.isUnencrypted {
                Text(
                    "Plain HTTP: the bearer token and the video cross the network "
                        + "unencrypted."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            }
            if !grid.openable.isEmpty {
                GroupButtons(grid: grid)
            }
            if grid.tiles.isEmpty {
                ContentUnavailableView("No cameras", systemImage: "video.slash")
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: Self.tileWidth), spacing: 8)], spacing: 8
            ) {
                ForEach(grid.tiles) { tile in
                    TileView(grid: grid, tile: tile)
                }
            }
            .padding(8)
        }
        // A refresh keeps the grid as it is, so a mark over it says that one is under way.
        .overlay(alignment: .top) {
            if connection.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .accessibilityLabel("Refreshing")
            }
        }
        // A camera that is added asks for the list again, and its sheet closes then.
        .onChange(of: connection.isRefreshing) { _, refreshing in
            if refreshing {
                discovery = nil
            }
        }
        .sheet(
            isPresented: Binding(
                get: { discovery != nil }, set: { if !$0 { discovery = nil } })
        ) {
            if let discovery {
                DiscoveryView(connection: connection, discovery: discovery) {
                    self.discovery = nil
                }
            }
        }
        .navigationTitle("Cameras")
        .toolbar {
            if grid.hasSound {
                SoundForAllButton(grid: grid)
            }
            Button("Arrange", systemImage: "arrow.up.arrow.down") {
                arranging = Arranging(group: nil)
            }
            // A bar of a Mac draws the picture alone, so the pointer is told what it does.
            .help("Arrange the cameras and the groups")
            // What is used less often is under one button, so the bar of an iPhone holds
            // three buttons at most.
            Menu("More", systemImage: "ellipsis.circle") {
                Button("Add Camera", systemImage: "plus") {
                    discovery = connection.discovery()
                }
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await connection.resume() }
                }
                .disabled(connection.isRefreshing)
                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") {
                    connection.signOut()
                }
            }
            .help("Add a camera, refresh, or sign out")
        }
    }
}

/// One opening of the sheet that arranges the cameras.
private struct Arranging: Identifiable {
    /// The identity of the opening, which no other opening has.
    let id = UUID()
    /// The group whose editor the sheet opens at, or nothing for the lists of the sheet.
    let group: UUID?
}
