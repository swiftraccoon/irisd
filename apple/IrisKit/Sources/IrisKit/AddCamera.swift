import Foundation
import IrisFFI
import Observation

/// The form that adds a camera to the daemon: what a person types, the lookup of the stream
/// URLs of the camera, and the request that adds it (`docs/research/15-apple-clients.md`
/// §3.16). The rules of the form are those of `iris-client`, which names the first problem
/// with what was typed.
///
/// The form holds the password of the camera in memory, and forgets it once the daemon has
/// added the camera. The password goes into the body of the two requests and nowhere else:
/// nothing prints the form, and a dump of it shows no field.
@MainActor @Observable
public final class AddCamera: CustomReflectable {
    /// What the form shows of its requests.
    public enum Phase: Equatable, Sendable {
        /// Nothing was asked.
        case idle
        /// The daemon asks the camera for its streams.
        case lookingUp
        /// The profiles of the camera filled the stream URLs; the value counts them.
        case filled(streams: Int)
        /// The daemon adds the camera.
        case adding
        /// The daemon added the camera.
        case added(Camera)
        /// The form or a request was refused.
        case refused(Refusal)

        /// What a person reads of a phase with no refusal, or nothing where there is nothing
        /// to say.
        public var caption: String? {
            switch self {
            case .idle, .added, .refused:
                nil
            case .lookingUp:
                "Asking the camera for its streams"
            case .filled(let streams):
                "\(streams) stream(s) from the profiles of the camera"
            case .adding:
                "Adding the camera"
            }
        }
    }

    /// What the form shows of its requests.
    public private(set) var phase = Phase.idle

    /// The camera picked among those the daemon found, when one was.
    let device: DiscoveredDevice?

    /// The id of the camera, as typed.
    public var id = ""
    /// The name a viewer shows for the camera, as typed.
    public var name: String
    /// The URL of the main stream, as typed or as a lookup filled it.
    public var rtspUrl = ""
    /// The URL of the sub stream, as typed or as a lookup filled it. An empty one leaves the
    /// sub stream to the daemon.
    public var subUrl = ""
    /// The user of the camera, as typed.
    public var username = ""
    /// The password of the camera, as typed.
    public var password = ""
    /// The port of the ONVIF device service of the camera.
    public var port: UInt16
    /// Whether the device service is reached over HTTPS. A change moves a port that is the
    /// default of the other scheme, as `iris-client` rules.
    public var isHttps: Bool {
        didSet {
            if isHttps != oldValue {
                port = portForScheme(port: port, scheme: isHttps ? .https : .http)
            }
        }
    }
    /// Whether the certificate of the camera is verified.
    public var verifiesCertificate = true
    /// Whether the daemon records the main stream.
    public var recordsMain = true
    /// Whether the daemon records the sub stream.
    public var recordsSub = true
    /// Whether the events of the camera come from its Dahua CGI.
    public var usesDahuaCgi = false
    /// Whether the events of the camera come from its ONVIF pull point.
    public var usesOnvifPullPoint = false

    /// Whether a request of the form is on its way. A form that is busy starts no other.
    public var isBusy: Bool { phase == .lookingUp || phase == .adding }

    /// Whether the origin is reached over plain HTTP, so the password of the camera crosses
    /// the network unencrypted in the two requests of the form.
    public var sendsPasswordUnencrypted: Bool { !origin.isEncrypted() }

    /// The label of the picked camera, as `iris-client` words it.
    public var deviceLabel: String? {
        device.map { IrisFFI.deviceLabel(device: $0) }
    }

    private let origin: ApiOrigin
    private let bearer: Bearer
    private let fetcher: any Fetching
    /// What follows an added camera: the connection lists its cameras again.
    private let added: @MainActor () async -> Void

    /// Makes the form of the daemon at `origin`. A picked `device` fills the scheme and the
    /// port of its service, and the name when it has one, as in the Linux viewer.
    init(
        origin: ApiOrigin, bearer: Bearer, fetcher: any Fetching, device: DiscoveredDevice?,
        added: @escaping @MainActor () async -> Void
    ) {
        self.origin = origin
        self.bearer = bearer
        self.fetcher = fetcher
        self.device = device
        self.added = added
        name = device?.name ?? ""
        port = device?.port ?? 80
        isHttps = device?.https ?? false
    }

    /// A dump of the form shows no field, so none shows the password.
    public nonisolated var customMirror: Mirror { Mirror(self, children: []) }

    /// Asks the daemon for the stream URLs of the camera: the one picked, or the host of
    /// the typed stream URL. The profiles fill the two stream URLs, and the events come from
    /// the ONVIF pull point after it, since the camera answered ONVIF.
    public func lookUp() async {
        guard !isBusy else {
            return
        }
        phase = .lookingUp
        do {
            let fields = LookupFields(
                device: device, port: port, https: isHttps, tlsVerify: verifiesCertificate,
                username: username)
            let request = try origin.streamUrls(
                fields: fields, rtspUrl: rtspUrl, password: password)
            let received = try await fetcher.send(request, bearer: bearer)
            let profiles = try origin.checkStreamUrls(head: received.head, body: received.body)
            if let main = profiles.mainUrl() {
                rtspUrl = main
                subUrl = profiles.subUrl() ?? ""
                usesOnvifPullPoint = true
                usesDahuaCgi = false
            }
            phase = .filled(streams: profiles.names().count)
        } catch {
            phase = .refused(Refusal(error, origin: origin.url()))
        }
    }

    /// Asks the daemon to add the camera of the form. Once it is added, the form forgets the
    /// password and the connection lists its cameras again. A refusal keeps what was typed
    /// for another try.
    public func add() async {
        guard !isBusy else {
            return
        }
        phase = .adding
        do {
            let fields = CameraFields(
                id: id, name: name, username: username, recordMain: recordsMain,
                recordSub: recordsSub, dahuaCgi: usesDahuaCgi,
                onvifPullPoint: usesOnvifPullPoint)
            let request = try origin.addCamera(
                fields: fields, rtspUrl: rtspUrl, subUrl: subUrl, password: password)
            let received = try await fetcher.send(request, bearer: bearer)
            let camera = try origin.checkAddCamera(
                head: received.head, body: received.body, id: id)
            password = ""
            phase = .added(camera)
            await added()
        } catch {
            phase = .refused(Refusal(error, origin: origin.url()))
        }
    }
}
