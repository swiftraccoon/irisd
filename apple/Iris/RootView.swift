import IrisKit
import SwiftUI

/// The view for each phase of the connection. When the app comes to the front on a phone, it
/// takes a handoff of the build tool if one is there. A Mac app is not told when it comes to
/// the front, and watches for the file (`IrisApp`).
///
/// The view tells the connection where the scene of the app stands, so that no live view
/// runs unseen. On a phone that is each phase of the scene. On a Mac it is whether the app
/// is seen, which the phase of a scene does not say there: a window that another app covers
/// has an active scene. The view reads the occlusion state of the application as it
/// appears, and again each time the application posts that the state changed.
///
/// The view of the cameras stays while the connection shows a camera list. A refresh that
/// lists other cameras makes the grid again, and that grid takes over what the grid before
/// it had on screen. So the views are not made again for it: a tile that stays is told of
/// no second appearance, and plays on.
struct RootView: View {
    let connection: Connection

    #if os(iOS)
        /// The phase of the scene, which a phone reports as the app comes and goes.
        @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some View {
        shown
            #if os(iOS)
                .onChange(of: scenePhase) { _, phase in
                    connection.moved(to: LiveGrid.Scene(phase))
                    if phase == .active {
                        Task { await connection.adopt(handoffIn: Handoff.directory()) }
                    }
                }
            #endif
            #if os(macOS)
                // An app whose window is not on screen as the view appears is not seen.
                // The grid then waits for the change that the application posts once the
                // window is on screen.
                .onAppear { tellWhetherSeen() }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: NSApplication.didChangeOcclusionStateNotification)
                ) { _ in
                    tellWhetherSeen()
                }
            #endif
    }

    #if os(macOS)
        /// Tells the connection the scene of an app that is seen or not. The app is seen
        /// while any part of any of its windows is on screen, so a sheet counts, and a
        /// window that is minimised, hidden, wholly covered, or on another Space does not.
        private func tellWhetherSeen() {
            let seen = NSApp.occlusionState.contains(.visible)
            connection.moved(to: LiveGrid.Scene(seen: seen))
        }
    #endif

    /// The view of the phase that the connection is in.
    @ViewBuilder private var shown: some View {
        switch connection.phase {
        case .signedOut:
            ConnectView(connection: connection, refusal: nil)
        case .refused(let refusal):
            ConnectView(connection: connection, refusal: refusal)
        case .connecting:
            ProgressView("Connecting")
        case .waitingForLocalNetwork:
            WaitingView()
        case .cameras:
            if let grid = connection.grid {
                // A refresh that lists other cameras makes the grid again while this phase
                // stays. The view keeps its identity through it, since that grid holds
                // what was on screen and no tile tells it again.
                CamerasView(connection: connection, grid: grid)
            }
        }
    }
}

/// What is shown while a probe waits to reach the daemon. The title names no permission: a
/// request fails the same way on a device with no network, and the wait cannot tell the two
/// apart until it ends.
struct WaitingView: View {
    #if os(macOS)
        /// Where a Mac keeps the switch of the local network for the app.
        private let settings = "System Settings > Privacy & Security > Local Network"
    #else
        /// Where an iPhone keeps the switch of the local network for the app.
        private let settings = "Settings > Privacy & Security > Local Network"
    #endif

    var body: some View {
        VStack(spacing: 12) {
            ProgressView("Waiting to reach the local network")
            Text(
                "If Iris asks to find devices on your local network, allow it. If Local Network "
                    + "access for Iris is off, turn it on in \(settings). Iris goes on once it "
                    + "reaches the daemon."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding()
    }
}

#if os(iOS)
    extension LiveGrid.Scene {
        /// The scene of the grid for a phase that the system reports. A phase that this
        /// build does not know changes nothing, as an inactive one.
        init(_ phase: ScenePhase) {
            switch phase {
            case .active:
                self = .active
            case .background:
                self = .background
            case .inactive:
                self = .inactive
            @unknown default:
                self = .inactive
            }
        }
    }
#endif
