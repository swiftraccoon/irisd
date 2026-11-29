import IrisKit
import SwiftUI

/// The view for each phase of the connection. When the app comes to the front on a phone, it
/// takes a handoff of the build tool if one is there. A Mac app is not told when it comes to
/// the front, and watches for the file (`IrisApp`).
struct RootView: View {
    let connection: Connection

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        shown
            .onChange(of: scenePhase) { _, phase in
                #if os(iOS)
                    connection.grid?.moved(to: LiveGrid.Scene(phase))
                #endif
                if phase == .active {
                    Task { await connection.adopt(handoffIn: Handoff.directory()) }
                }
            }
    }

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
        private let settings = "System Settings > Privacy & Security > Local Network"
    #else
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
