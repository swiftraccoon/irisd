import IrisKit
import SwiftUI

/// The views of the cameras the daemon listed: the grid of tiles, the one camera that is
/// focused, or the recordings of a camera.
struct CamerasView: View {
    let connection: Connection
    let grid: LiveGrid

    /// The search for cameras on the network, while the sheet that adds a camera is open.
    @State private var discovery: Discovery?

    #if os(macOS)
        private static let tileWidth: CGFloat = 280
    #else
        private static let tileWidth: CGFloat = 160
    #endif

    var body: some View {
        NavigationStack {
            if let playback = grid.playback {
                PlaybackView(grid: grid, playback: playback)
            } else if let focused = grid.focused {
                FocusView(grid: grid, tile: focused) { camera in
                    await connection.remove(camera)
                }
            } else {
                tiles
            }
        }
    }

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
            Button("Add Camera", systemImage: "plus") {
                discovery = connection.discovery()
            }
            Button("Refresh") {
                Task { await connection.resume() }
            }
            Button("Sign Out") {
                connection.signOut()
            }
        }
    }
}
