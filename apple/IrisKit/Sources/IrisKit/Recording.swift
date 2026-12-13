import Foundation
import IrisFFI

/// A recorded window of one stream of a camera, as playback takes it: what the daemon
/// answered for the window, checked by `iris-client`, once. The timeline and the player read
/// the one recording, so a recording appended between two fetches cannot set them apart.
struct Recording: Sendable {
    /// The window.
    let window: TimeWindow
    /// What the stream recorded in the window.
    let segments: [Segment]
    /// The events of the camera in the window.
    let events: [EventRecord]
    /// The playlists a player is handed, or nothing when nothing was recorded in the window.
    let selection: PlaybackSelection?
    /// The timeline of the window, which maps through the playlists of the selection.
    let timeline: Timeline
}

/// What fetches the recording of a window from the daemon, as the Linux viewer fetches one
/// (`docs/research/15-apple-clients.md` §4). It asks for the segments of the stream and
/// then for the playlists. Beside them it asks for the events of the camera, page after
/// page until the daemon has no more. So a window waits for the slower of the two, and not
/// for one after the other. The refusal of the window is the first in this order, whichever
/// arrived first: that of the segments, that of the events, that of the playlists.
///
/// A window in which nothing was recorded is asked for no playlist: the daemon answers one
/// with 404. The sound of a camera is asked for with its main stream alone. A window whose
/// sound does not arrive plays its picture alone, since a window without recorded sound
/// answers 404 too.
struct RecordingLoader: Sendable {
    let origin: ApiOrigin
    let bearer: Bearer
    let fetcher: any Fetching

    /// The recording of the stream `kind` of `camera` in `window`, or why it cannot be shown.
    func load(
        camera: Camera, kind: StreamKind, window: TimeWindow
    ) async -> Result<Recording, Refusal> {
        do {
            return .success(try await recording(of: camera, kind: kind, in: window))
        } catch {
            return .failure(Refusal(error, origin: origin.url()))
        }
    }

    /// Keeps the footage around `event` from retention until `until`, in microseconds since
    /// the Unix epoch, or releases it when `until` is nothing. It gives `recording` with the
    /// event as the daemon lists it after the change.
    func keep(
        _ event: EventRecord, until: Int64?, in recording: Recording
    ) async -> Result<Recording, Refusal> {
        do {
            let received = try await answer(to: origin.retainEvent(id: event.id, until: until))
            let kept = try origin.checkRetainEvent(
                head: received.head, body: received.body, id: event.id)
            let timeline = try recording.timeline.replacing(event: kept)
            return .success(
                Recording(
                    window: recording.window, segments: recording.segments,
                    events: timeline.events(), selection: recording.selection,
                    timeline: timeline))
        } catch {
            return .failure(Refusal(error, origin: origin.url()))
        }
    }

    /// The answer to `request`: its head and what the transport holds of its body.
    private func answer(to request: HttpRequest) async throws -> Received {
        try await fetcher.send(request, bearer: bearer)
    }

    /// The events of `camera` in `window`, oldest first: asked page after page through the
    /// pages of the binding until the daemon has no more. Throws the first refusal of a page.
    func events(of camera: String, in window: TimeWindow) async throws -> [EventRecord] {
        let pages = try origin.eventPages(camera: camera, window: window)
        while let request = pages.request() {
            let received = try await answer(to: request)
            try pages.answer(head: received.head, body: received.body)
        }
        return pages.events()
    }

    /// The checked playlist of the stream `kind` of the camera `id` in `window`.
    private func playlist(
        of id: String, kind: StreamKind, in window: TimeWindow
    ) async throws -> VodPlaylist {
        let received = try await answer(
            to: origin.vodPlaylist(camera: id, kind: kind, window: window))
        return try origin.checkVodPlaylist(
            head: received.head, body: received.body, window: window)
    }

    /// The playlists a player is handed for the stream `kind` of `camera` in `window`: the
    /// picture, and the sound of a main stream when the camera records sound and its
    /// playlist arrives.
    private func selection(
        of camera: Camera, kind: StreamKind, in window: TimeWindow
    ) async throws -> PlaybackSelection {
        let video = try await playlist(of: camera.id, kind: kind, in: window)
        var audio: VodPlaylist?
        if kind == .main, camera.hasAudio {
            audio = try? await playlist(of: camera.id, kind: .audio, in: window)
        }
        return PlaybackSelection(video: video, audio: audio)
    }

    /// The recording of the stream `kind` of `camera` in `window`. The events are fetched
    /// beside the segments and the playlists, and joined before the timeline is made.
    /// Throws the first refusal in the order of the segments, the events, the playlists.
    private func recording(
        of camera: Camera, kind: StreamKind, in window: TimeWindow
    ) async throws -> Recording {
        async let listed = events(of: camera.id, in: window)
        let received = try await answer(
            to: origin.segments(camera: camera.id, kind: kind, window: window))
        let segments = try origin.checkSegments(
            head: received.head, body: received.body, window: window)
        // A refusal of the playlists is held until the events are in, since a refusal of
        // the events comes before it.
        var chosen: Result<PlaybackSelection?, any Error> = .success(nil)
        if !segments.isEmpty {
            do {
                chosen = .success(try await selection(of: camera, kind: kind, in: window))
            } catch {
                chosen = .failure(error)
            }
        }
        let events = try await listed
        let selection = try chosen.get()
        let timeline = try Timeline(
            window: window, segments: segments, selection: selection, events: events)
        return Recording(
            window: window, segments: segments, events: events, selection: selection,
            timeline: timeline)
    }
}
