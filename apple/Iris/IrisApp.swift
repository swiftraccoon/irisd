import IrisKit
import SwiftUI

/// The app: one window over one connection. At launch it connects with a handoff of the build
/// tool when one is there, and otherwise with the origin and the bearer of the last run. On a Mac
/// the scene is a single window, and the app quits when that window closes.
@main
struct IrisApp: App {
    /// The connection of the app to its daemon, which every view shows. It lives as long
    /// as the app does.
    @State private var connection = Connection.live()

    /// The watch that tells the Mac app of a handoff that arrives while it is open.
    @State private var watch: HandoffWatch?

    private var root: some View {
        RootView(connection: connection)
            .task {
                let directory = Handoff.directory()
                #if os(macOS)
                    // A phone is handed its file before the app is launched. Nothing
                    // says that the copy made there arrives whole, so nothing reads
                    // it while it arrives.
                    if let directory {
                        let connection = connection
                        watch = HandoffWatch(directory: directory) {
                            Task { await connection.adopt(handoffIn: directory) }
                        }
                    }
                #endif
                await connection.start(handoffIn: directory)
            }
    }

    var body: some Scene {
        #if os(macOS)
            // One window: a second one would connect again, and close what the first shows.
            // The app quits when its window closes, so a closed window plays nothing. A
            // window that is open and not seen runs nothing either (`RootView`).
            Window("Iris", id: "main") { root }
        #else
            WindowGroup { root }
        #endif
    }
}
