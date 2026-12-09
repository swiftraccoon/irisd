import Foundation
import IrisFFI
import Observation

/// The connection of the app to one daemon: the model that the views show. It takes the text
/// of an origin and of a bearer to the camera list of the daemon, or to one refusal that says
/// what to do.
///
/// Nothing is sent before the origin is accepted and a bearer is at hand. A bearer belongs to
/// its origin: an empty bearer field means the bearer saved for the origin typed, never that of
/// another origin.
@MainActor @Observable
public final class Connection {
    /// Where the connection stands, which is what the app shows.
    public enum Phase: Equatable {
        /// No daemon is connected, and none is being reached.
        case signedOut
        /// A request is on its way.
        case connecting
        /// A request failed as not connected, and a probe waits to reach the daemon. The wait
        /// is shown, because it can last as long as a request waits for its answer.
        case waitingForLocalNetwork
        /// The daemon listed its cameras.
        case cameras([Camera])
        /// The connection was refused, with what to do about it.
        case refused(Refusal)
    }

    /// The key of the saved origin in the defaults of the app.
    static let originKey = "irisd.origin"

    /// Where the connection stands.
    public private(set) var phase: Phase = .signedOut {
        didSet { regrid() }
    }

    /// The live views of the cameras, while the connection shows a camera list. A connection
    /// that leaves the list closes its grid, so no feed outlives a sign-out or a refusal. A
    /// connection that lists its cameras again makes its grid afresh.
    public private(set) var grid: LiveGrid?

    /// The origin of the last connection that had an origin and a bearer.
    public var origin: ApiOrigin? { signedIn?.origin }

    /// The text of the origin field, which starts as the origin of the last connection.
    public var originText: String

    /// Whether the origin is reached over plain HTTP, so the bearer and the video cross the
    /// network unencrypted.
    public var isUnencrypted: Bool {
        origin.map { !$0.isEncrypted() } ?? false
    }

    private let fetcher: any Fetching
    private let store: any BearerStore
    private let probe: any LocalNetworkProbing
    private let defaults: UserDefaults
    private let sockets: any LiveConnecting
    private let session: any AudioSession
    /// What downloads the exports of the playbacks of the connection.
    private let downloader: any Downloading
    /// Where the export of a playback keeps its file. An export that starts empties it.
    private let exports: URL

    /// The origin and its bearer, while the connection has them. They are kept as one value,
    /// so a sign-out forgets the bearer with the origin. The live tiles carry the bearer.
    private var signedIn: (origin: ApiOrigin, bearer: Bearer)?

    /// The number of the last attempt. An attempt that another has followed sets no phase.
    private var attempt = 0

    /// Where the scene of the app stands, as the connection was last told. A grid that is made
    /// is told it.
    private var scene = LiveGrid.Scene.active

    /// Makes a connection over a transport, a store of bearers, a probe, and the defaults that
    /// remember the origin. Its live tiles open their sessions over `URLSession`.
    public convenience init(
        fetcher: any Fetching, store: any BearerStore, probe: any LocalNetworkProbing,
        defaults: UserDefaults
    ) {
        self.init(
            fetcher: fetcher, store: store, probe: probe, defaults: defaults,
            sockets: LiveSockets(), session: DeviceAudio())
    }

    /// Makes a connection whose live tiles open their sessions through `sockets` and play
    /// their sound over the audio of `session`.
    init(
        fetcher: any Fetching, store: any BearerStore, probe: any LocalNetworkProbing,
        defaults: UserDefaults, sockets: any LiveConnecting, session: any AudioSession,
        downloader: any Downloading = Downloader(),
        exports: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("IrisExports", isDirectory: true)
    ) {
        self.downloader = downloader
        self.exports = exports
        self.fetcher = fetcher
        self.store = store
        self.probe = probe
        self.defaults = defaults
        self.sockets = sockets
        self.session = session
        originText = defaults.string(forKey: Self.originKey) ?? ""
    }

    /// The connection of the app: over `URLSession`, the Keychain, and the Network framework.
    public static func live() -> Connection {
        Connection(
            fetcher: Transport(), store: KeychainStore(), probe: LocalNetworkProbe(),
            defaults: .standard)
    }

    /// Connects to the origin of `originText` with the bearer typed as `bearerText`. An empty
    /// `bearerText` means the bearer saved for that origin. A bearer that was typed is saved
    /// for the origin, and the origin is remembered, before the first request.
    public func connect(bearerText: String) async {
        attempt += 1
        let origin: ApiOrigin
        let bearer: Bearer
        do {
            // `iris-client` drops the white space around the text of an origin.
            origin = try ApiOrigin.parse(text: originText)
            let typed = bearerText.trimmingCharacters(in: .whitespacesAndNewlines)
            let found = try typed.isEmpty ? store.bearer(for: origin) : Bearer(typed)
            guard let found else {
                phase = .refused(.bearerEmpty)
                return
            }
            if !typed.isEmpty {
                try store.save(found, for: origin)
            }
            bearer = found
        } catch {
            phase = .refused(Refusal(error, origin: originText))
            return
        }
        defaults.set(origin.url(), forKey: Self.originKey)
        await list(origin, with: bearer)
    }

    /// Connects to the remembered origin with the bearer saved for it. It does nothing when no
    /// origin is remembered, the remembered text is no origin, or no bearer is saved for it. A
    /// refusal of the Keychain is shown, since the bearer could not be read.
    public func resume() async {
        guard let remembered = defaults.string(forKey: Self.originKey),
            let origin = try? ApiOrigin.parse(text: remembered)
        else {
            return
        }
        let bearer: Bearer?
        do {
            bearer = try store.bearer(for: origin)
        } catch {
            attempt += 1
            phase = .refused(Refusal(error, origin: origin.url()))
            return
        }
        guard let bearer else {
            return
        }
        attempt += 1
        await list(origin, with: bearer)
    }

    /// Starts the connection at the launch of the app. It connects with the handoff in
    /// `directory` when one is there, and connects again as `resume()` does otherwise.
    public func start(handoffIn directory: URL?) async {
        if await !adopted(from: directory) {
            await resume()
        }
    }

    /// Connects with the handoff in `directory` when one is there, and does nothing otherwise.
    /// The app calls it when it comes to the front. It does not connect again without a
    /// handoff. An alert of the system sends the app to the back and to the front while an
    /// attempt waits behind it, and a second attempt would end that one.
    public func adopt(handoffIn directory: URL?) async {
        _ = await adopted(from: directory)
    }

    /// The scene of the app moved to `scene`. The grid is told, and so is each grid that is
    /// made later. A camera list that arrives while the scene is in the background makes a
    /// grid that runs nothing until the scene is active again. A scene that is inactive
    /// changes nothing, as in the grid.
    public func moved(to scene: LiveGrid.Scene) {
        if scene != .inactive {
            self.scene = scene
        }
        grid?.moved(to: scene)
    }

    /// Takes the handoff in `directory` and connects with it, as with an origin and a bearer
    /// that were typed. It says whether there was one.
    private func adopted(from directory: URL?) async -> Bool {
        guard let directory, let handed = Handoff.take(from: directory) else {
            return false
        }
        originText = handed.origin
        await connect(bearerText: handed.bearer.token)
        return true
    }

    /// The live tile of the stream `kind` of `camera`: its feed at the origin of the
    /// connection, with the bearer of the connection, and the layer it is drawn in. It gives
    /// nothing while no camera list is shown, and for a camera whose id is none.
    ///
    /// The tile of the main stream of a camera with sound has the switch of that sound, over
    /// the audio feed of the camera. Its picture is held against the sound once the sound
    /// plays (`docs/research/15-apple-clients.md` §4).
    public func tile(for camera: Camera, kind: StreamKind) -> LiveTile? {
        guard case .cameras = phase, let signedIn else {
            return nil
        }
        func feed(of kind: StreamKind) -> LiveFeed? {
            try? LiveFeed(
                origin: signedIn.origin, camera: camera.id, kind: kind, bearer: signedIn.bearer,
                sockets: sockets, pause: LiveFeed.sleep)
        }
        guard let picture = feed(of: kind) else {
            return nil
        }
        let sink = LayerSink()
        // A view of the main stream is a focused one, which may float.
        let pictureInPicture =
            kind == .main
            ? PictureInPicture(floating: floating(over: sink.layer), session: session) : nil
        guard kind == .main, camera.hasAudio, let audio = feed(of: .audio) else {
            let view = LiveView(feed: picture, taker: pictureInput(of: kind, into: sink))
            return LiveTile(
                camera: camera, kind: kind, view: view, layer: sink.layer,
                pictureInPicture: pictureInPicture)
        }
        // The sound plays under the synchronizer of the picture, and one pairing places both.
        let inputs = pairedInputs(picture: sink, sound: AudioSink(under: sink.synchronizer))
        return LiveTile(
            camera: camera, kind: kind, view: LiveView(feed: picture, taker: inputs.picture),
            layer: sink.layer,
            sound: SoundSwitch(
                view: LiveView(feed: audio, taker: inputs.sound), session: session),
            pictureInPicture: pictureInPicture)
    }

    /// Closes the grid, and makes the grid of the camera list when the connection shows one.
    private func regrid() {
        grid?.close()
        guard case .cameras(let cameras) = phase else {
            grid = nil
            return
        }
        grid = LiveGrid(
            cameras: cameras, cap: LiveGrid.cap,
            make: { [weak self] camera, kind in self?.tile(for: camera, kind: kind) },
            recordings: { [weak self] camera in self?.playback(of: camera) })
        grid?.moved(to: scene)
    }

    /// The playback of the recordings of `camera`, fetched at the origin of the connection
    /// with its bearer and played by the player of the platform. It opens on the hour before
    /// the present. It gives nothing while no camera list is shown.
    func playback(of camera: Camera) -> Playback? {
        guard case .cameras = phase, let signedIn else {
            return nil
        }
        let loader = RecordingLoader(
            origin: signedIn.origin, bearer: signedIn.bearer, fetcher: fetcher)
        return Playback(
            camera: camera,
            load: { camera, kind, window in
                await loader.load(camera: camera, kind: kind, window: window)
            },
            player: AVRecordedPlayer(session: session),
            export: Export(
                camera: camera, origin: signedIn.origin, bearer: signedIn.bearer,
                downloader: downloader, directory: exports),
            thumbnails: Thumbnails(
                camera: camera, origin: signedIn.origin, bearer: signedIn.bearer,
                fetcher: fetcher, maker: KeyframeImages()),
            keep: { event, until, recording in
                await loader.keep(event, until: until, in: recording)
            },
            now: { Int64(Date().timeIntervalSince1970 * 1_000_000) })
    }

    /// The search for cameras on the network of the daemon, at the origin of the connection
    /// with its bearer. It gives nothing while no camera list is shown.
    public func discovery() -> Discovery? {
        guard case .cameras = phase, let signedIn else {
            return nil
        }
        return Discovery(origin: signedIn.origin, bearer: signedIn.bearer, fetcher: fetcher)
    }

    /// The form that adds a camera to the daemon, at the origin of the connection with its
    /// bearer, with `device` picked when a search found it. The connection lists its cameras
    /// again once the form added one. It gives nothing while no camera list is shown.
    public func addCamera(picking device: DiscoveredDevice? = nil) -> AddCamera? {
        guard case .cameras = phase, let signedIn else {
            return nil
        }
        return AddCamera(
            origin: signedIn.origin, bearer: signedIn.bearer, fetcher: fetcher, device: device,
            added: { [weak self] in await self?.relist() })
    }

    /// Asks the daemon to remove `camera`, which the API added, and lists the cameras again
    /// once it is removed, unless another attempt or a sign-out followed the request. The grid
    /// of that list holds no tile for the camera, and its feeds close with the grid before. It
    /// gives the refusal of a removal that failed, which leaves the list as it is. It does
    /// nothing while no camera list is shown.
    public func remove(_ camera: Camera) async -> Refusal? {
        guard case .cameras = phase, let signedIn else {
            return nil
        }
        let mine = attempt
        do {
            let request = try signedIn.origin.removeCamera(camera: camera.id)
            let received = try await fetcher.send(request, bearer: signedIn.bearer)
            try signedIn.origin.checkRemoveCamera(head: received.head, body: received.body)
        } catch {
            return Refusal(error, origin: signedIn.origin.url())
        }
        guard mine == attempt else {
            return nil
        }
        await relist()
        return nil
    }

    /// Lists the cameras of the daemon again, with the origin and the bearer the connection
    /// has. It counts an attempt, so a list it follows sets no phase. It does nothing once
    /// the connection has none.
    private func relist() async {
        guard let signedIn else {
            return
        }
        attempt += 1
        await list(signedIn.origin, with: signedIn.bearer)
    }

    /// Forgets the bearer of the origin and returns to signed out. A refusal of the Keychain is
    /// shown, since the bearer is then still kept.
    public func signOut() {
        attempt += 1
        do {
            if let origin {
                try store.forget(for: origin)
            }
            signedIn = nil
            phase = .signedOut
        } catch {
            phase = .refused(Refusal(error, origin: originText))
        }
    }

    /// Asks `origin` for its camera list and shows the outcome. A request that fails as not
    /// connected is probed first: the system gives that error for a denial of the local
    /// network as for no network. When the probe reaches the daemon, the request runs once
    /// more, and a second failure is shown as it is.
    private func list(_ origin: ApiOrigin, with bearer: Bearer) async {
        let mine = attempt
        signedIn = (origin, bearer)
        phase = .connecting
        let request = origin.cameras()
        var outcome = await cameras(request, of: origin, with: bearer)
        if case .failure(let error as URLError) = outcome, error.code == .notConnectedToInternet {
            guard mine == attempt else { return }
            phase = .waitingForLocalNetwork
            let (host, port) = Self.endpoint(of: origin)
            let wait = Duration.seconds(request.readIdle())
            switch await probe.probe(host: host, port: port, within: wait) {
            case .reached:
                guard mine == attempt else { return }
                phase = .connecting
                outcome = await cameras(request, of: origin, with: bearer)
            case .localNetworkDenied:
                outcome = .failure(Denied.localNetwork)
            case .unreachable:
                break
            }
        }
        guard mine == attempt else { return }
        switch outcome {
        case .success(let cameras):
            phase = .cameras(cameras)
        case .failure(Denied.localNetwork):
            phase = .refused(.localNetworkDenied)
        case .failure(let error):
            phase = .refused(Refusal(error, origin: origin.url()))
        }
    }

    /// What the probe found when the system denies the app the local network.
    private enum Denied: Error {
        case localNetwork
    }

    /// Sends `request` and checks its answer as the camera list of `origin`.
    private func cameras(
        _ request: HttpRequest, of origin: ApiOrigin, with bearer: Bearer
    ) async -> Result<[Camera], any Error> {
        do {
            let received = try await fetcher.send(request, bearer: bearer)
            return .success(try origin.checkCameras(head: received.head, body: received.body))
        } catch {
            return .failure(error)
        }
    }

    /// The host and the port that a probe of `origin` connects to. An origin that names no
    /// port has the port of its scheme: 443 for `https`, and 80 for `http`.
    private static func endpoint(of origin: ApiOrigin) -> (host: String, port: UInt16) {
        let parts = URLComponents(string: origin.url())
        let standard: UInt16 = origin.isEncrypted() ? 443 : 80
        return (parts?.host ?? "", parts?.port.flatMap(UInt16.init(exactly:)) ?? standard)
    }
}
