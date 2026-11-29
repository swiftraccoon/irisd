import AVFoundation
import IrisFFI
import Synchronization

/// What the loader answers a request of a player with.
enum PlaylistAnswer: Equatable, Sendable {
    /// The body of a playlist, with the content type a player takes it under.
    case body(Data, contentType: String)
    /// Nothing: the URL names no playlist that the loader holds.
    case absent
}

/// The URLs under which a player asks the loader for the playlists of a selection. Each is
/// the scheme of the app, one host, and the name of the playlist as the one component of the
/// path. The entry names the playlists beside it by their names alone, so a player asks for
/// each under the same scheme and host.
enum PlaylistURL {
    /// The scheme of the app, which no loader of the system answers: a player hands a
    /// request under it to the delegate of its asset
    /// (`docs/research/15-apple-clients.md` §3.2).
    static let scheme = "iris-playlist"
    /// The host of every URL of the loader.
    static let host = "recording"

    /// The URL of the playlist named `name`, or nothing for a name that is no one component
    /// of a path.
    static func url(of name: String) -> URL? {
        guard let url = URL(string: "\(scheme)://\(host)/\(name)"), self.name(of: url) == name
        else {
            return nil
        }
        return url
    }

    /// The name of the playlist that `url` asks for, or nothing for a URL that is none of the
    /// loader. Such a URL has another scheme or host, a user or a port, a query or a
    /// fragment, or a path that is not one component.
    static func name(of url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == scheme, parts.host == host, parts.user == nil, parts.port == nil,
            parts.query == nil, parts.fragment == nil, parts.path.hasPrefix("/")
        else {
            return nil
        }
        let name = parts.path.dropFirst()
        return name.isEmpty || name.contains("/") ? nil : String(name)
    }
}

/// The content type a player takes a playlist under through a resource loader (§3.2).
private let playlistType = "public.m3u-playlist"

/// What a player is answered for `url` from `selection`: the body of the playlist that the
/// URL names, or nothing. A request without a URL, a URL that is none of the loader, a name
/// the selection does not hold, and no selection each give nothing.
func playlistAnswer(for url: URL?, in selection: PlaybackSelection?) -> PlaylistAnswer {
    guard let url, let name = PlaylistURL.name(of: url),
        let body = selection?.body(name: name)
    else {
        return .absent
    }
    return .body(body, contentType: playlistType)
}

/// Hands a player the playlists of the recording that is played. The player fetches a
/// playlist through the delegate of its asset, since the bearer cannot ride on a request of
/// the player. It fetches the media itself, by the capabilities in the URLs of the playlist
/// (`docs/research/15-apple-clients.md` §4).
///
/// The loader holds one selection, replaced whole as a window loads, and none once playback
/// is left. The bodies of a selection carry media capabilities, so the loader keeps none
/// longer than that.
final class PlaylistLoader: NSObject, Sendable {
    private let held = Mutex<PlaybackSelection?>(nil)

    /// Holds `selection` in place of what the loader held, or nothing.
    func hold(_ selection: PlaybackSelection?) {
        held.withLock { $0 = selection }
    }

    /// What a player is answered for `url` from the selection the loader holds.
    func answer(for url: URL?) -> PlaylistAnswer {
        playlistAnswer(for: url, in: held.withLock { $0 })
    }
}

extension PlaylistLoader: AVAssetResourceLoaderDelegate {
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard case .body(let body, let type) = answer(for: loadingRequest.request.url) else {
            // The loader cannot load it, and the player fails the request.
            return false
        }
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = type
            information.contentLength = Int64(body.count)
            information.isByteRangeAccessSupported = false
        }
        loadingRequest.dataRequest?.respond(with: body)
        loadingRequest.finishLoading()
        return true
    }
}
