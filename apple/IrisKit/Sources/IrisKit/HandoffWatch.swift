import Foundation

/// A watch on the directory of handoffs, which reports each change of its contents. The Mac
/// app keeps one, so it takes a handoff that arrives while it is open: nothing tells a Mac app
/// that is in front already that a file was left for it.
///
/// A report says that something changed, and not what. The build tool moves a whole file into
/// place under the name of a handoff, so a report never finds a part of one.
public final class HandoffWatch {
    private let source: any DispatchSourceFileSystemObject

    /// Watches `directory`, which it makes when it is absent, and calls `changed` on the main
    /// queue at each change of its contents, until the watch is dropped. It gives nothing when
    /// the directory cannot be made or opened.
    public init?(directory: URL, changed: @escaping @Sendable () -> Void) {
        // A directory that cannot be made cannot be opened either.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            return nil
        }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler(handler: changed)
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit {
        source.cancel()
    }
}
