import Foundation
import IrisFFI
import Synchronization
import Testing

@testable import IrisKit

/// A password that no text a test captures may hold.
private let password = "a-sentinel-password"

/// A daemon that answers the requests of the form, which a test scripts.
private final class ProvisioningDaemon: Fetching, Sendable {
    /// One request the daemon was sent.
    struct Sent: Equatable, Sendable {
        let method: String
        let path: String
        let token: String
        let body: String
    }

    private struct State {
        var replies: [(UInt16, String)]
        var sent: [Sent] = []
        var held = false
    }

    private let state: Mutex<State>

    /// Each request, in order.
    var sent: [Sent] { state.withLock { $0.sent } }

    /// Makes a daemon that gives each status and body of `replies` in order.
    init(_ replies: [(UInt16, String)]) {
        state = Mutex(State(replies: replies))
    }

    /// Requests wait while `held`.
    func hold(_ held: Bool) {
        state.withLock { $0.held = held }
    }

    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let url = try #require(URLComponents(string: request.url()))
        let reply = state.withLock { state in
            let body = String(decoding: request.body() ?? Data(), as: UTF8.self)
            state.sent.append(
                Sent(method: request.method(), path: url.path, token: bearer.token, body: body))
            return state.replies.isEmpty ? nil : state.replies.removeFirst()
        }
        while state.withLock({ $0.held }) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        guard let reply else {
            throw URLError(.cannotConnectToHost)
        }
        let head = AnswerHead(
            status: reply.0, contentType: "application/json", finalUrl: request.url())
        return Received(head: head, body: Data(reply.1.utf8))
    }
}

/// How often a form told its connection that a camera was added.
@MainActor private final class Told {
    var times = 0
}

private let twoProfiles = """
    [{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"},
     {"token":"p2","name":"sub","url":"rtsp://192.0.2.9/2"}]
    """
private let oneProfile = #"[{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"}]"#
private let garage = #"{"id":"cam8","name":"Garage","provisioned":true}"#

/// A camera that a search found, at an HTTPS service.
private let found = DiscoveredDevice(
    endpoint: "urn:uuid:1", host: "192.0.2.5", port: 8443, https: true, name: "Garage",
    hardware: nil, location: nil)

/// A form over `daemon`, with `device` picked, that counts in `told`.
@MainActor private func form(
    _ daemon: ProvisioningDaemon, picking device: DiscoveredDevice? = nil, told: Told = Told(),
    at origin: String = "https://nvr.example:8443"
) throws -> AddCamera {
    AddCamera(
        origin: try ApiOrigin.parse(text: origin),
        bearer: try #require(Bearer("sentinel-token")), fetcher: daemon, device: device,
        added: { told.times += 1 })
}

/// A form over `daemon` that is filled as a person fills one for the camera `cam8`.
@MainActor private func filled(_ daemon: ProvisioningDaemon, told: Told = Told()) throws
    -> AddCamera
{
    let form = try form(daemon, told: told)
    form.id = "cam8"
    form.name = "Garage"
    form.rtspUrl = "rtsp://192.0.2.9/live"
    form.username = "viewer"
    form.password = password
    return form
}

/// The JSON object that `text` is.
private func object(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

@MainActor @Test func aFormOpensAsTheLinuxViewerOpensItsOwn() throws {
    let form = try form(ProvisioningDaemon([]))
    #expect(form.phase == .idle && form.device == nil && form.deviceLabel == nil)
    #expect(form.port == 80 && !form.isHttps && form.verifiesCertificate)
    #expect(form.recordsMain && form.recordsSub)
    #expect(!form.usesDahuaCgi && !form.usesOnvifPullPoint)
    #expect(form.name.isEmpty && !form.isBusy)
}

@MainActor @Test func aFormOverTlsSendsThePasswordEncrypted() throws {
    #expect(try !form(ProvisioningDaemon([])).sendsPasswordUnencrypted)
}

@MainActor @Test func aFormOverPlainHttpSaysThatThePasswordCrossesUnencrypted() throws {
    let plain = try form(ProvisioningDaemon([]), at: "http://127.0.0.1:8554")
    #expect(plain.sendsPasswordUnencrypted)
}

@MainActor @Test func aPickedCameraFillsItsServiceWithItsName() throws {
    let form = try form(ProvisioningDaemon([]), picking: found)
    #expect(form.isHttps && form.port == 8443 && form.name == "Garage")
    #expect(form.deviceLabel == "Garage (https://192.0.2.5:8443)")
}

@MainActor @Test func aPickedCameraWithoutANameLeavesTheNameEmpty() throws {
    let nameless = DiscoveredDevice(
        endpoint: "urn:uuid:2", host: "192.0.2.6", port: 80, https: false, name: nil,
        hardware: "Dome", location: nil)
    #expect(try form(ProvisioningDaemon([]), picking: nameless).name.isEmpty)
}

@MainActor @Test func aDefaultPortFollowsTheScheme() throws {
    let form = try form(ProvisioningDaemon([]))
    form.isHttps = true
    #expect(form.port == 443)
    form.isHttps = false
    #expect(form.port == 80)
}

@MainActor @Test func aTypedPortStaysWhenTheSchemeChanges() throws {
    let form = try form(ProvisioningDaemon([]))
    form.port = 8080
    form.isHttps = true
    #expect(form.port == 8080)
}

@MainActor @Test func aLookupAsksTheDaemonForTheStreamsOfTheTypedHost() async throws {
    let daemon = ProvisioningDaemon([(200, twoProfiles)])
    let form = try filled(daemon)
    await form.lookUp()
    let sent = try #require(daemon.sent.first)
    #expect(sent.method == "POST" && sent.path == "/api/onvif/streams")
    #expect(sent.token == "sentinel-token" && daemon.sent.count == 1)
    let body = try object(sent.body)
    #expect(body["host"] as? String == "192.0.2.9" && body["http_port"] as? Int == 80)
    #expect(body["https"] as? Bool == false && body["tls_verify"] as? Bool == true)
    #expect(body["username"] as? String == "viewer" && body["password"] as? String == password)
}

@MainActor @Test func aLookupAsksThePickedCameraAtTheServiceOfTheForm() async throws {
    let daemon = ProvisioningDaemon([(200, twoProfiles)])
    let form = try form(daemon, picking: found)
    form.username = "viewer"
    form.verifiesCertificate = false
    await form.lookUp()
    let body = try object(try #require(daemon.sent.first).body)
    #expect(body["host"] as? String == "192.0.2.5" && body["http_port"] as? Int == 8443)
    #expect(body["https"] as? Bool == true && body["tls_verify"] as? Bool == false)
}

@MainActor @Test func aLookupFillsTheTwoUrlsFromTheProfiles() async throws {
    let form = try filled(ProvisioningDaemon([(200, twoProfiles)]))
    form.usesDahuaCgi = true
    await form.lookUp()
    #expect(form.rtspUrl == "rtsp://192.0.2.9/1" && form.subUrl == "rtsp://192.0.2.9/2")
    #expect(form.phase == .filled(streams: 2))
}

@MainActor @Test func aCameraThatAnsweredOnvifGivesItsEventsThroughOnvif() async throws {
    let form = try filled(ProvisioningDaemon([(200, twoProfiles)]))
    form.usesDahuaCgi = true
    await form.lookUp()
    #expect(form.usesOnvifPullPoint && !form.usesDahuaCgi)
}

@MainActor @Test func aLookupOfOneProfileEmptiesTheSubUrl() async throws {
    let form = try filled(ProvisioningDaemon([(200, oneProfile)]))
    form.subUrl = "rtsp://192.0.2.9/old"
    await form.lookUp()
    #expect(form.rtspUrl == "rtsp://192.0.2.9/1" && form.subUrl.isEmpty)
    #expect(form.phase == .filled(streams: 1))
}

@MainActor @Test func aLookupWithoutACameraIsRefusedBeforeAnyRequest() async throws {
    let daemon = ProvisioningDaemon([(200, twoProfiles)])
    let form = try form(daemon)
    form.username = "viewer"
    await form.lookUp()
    let text = "pick a discovered camera or type the camera's RTSP URL first"
    #expect(form.phase == .refused(.form(text)) && daemon.sent.isEmpty)
}

@MainActor @Test func aLookupThatTheDaemonRefusesShowsItsRefusal() async throws {
    let refused = #"{"error":"the camera refused the credentials"}"#
    let form = try filled(ProvisioningDaemon([(502, refused)]))
    await form.lookUp()
    guard case .refused(.refused(let text)) = form.phase else {
        Issue.record("the phase is \(form.phase)")
        return
    }
    #expect(text.contains("the camera refused the credentials"))
    #expect(form.rtspUrl == "rtsp://192.0.2.9/live" && !form.usesOnvifPullPoint)
}

@MainActor @Test func aLookupThatIsNotAnsweredShowsThat() async throws {
    let form = try filled(ProvisioningDaemon([]))
    await form.lookUp()
    #expect(form.phase == .refused(.notAnswering(origin: "https://nvr.example:8443/")))
}

@MainActor @Test func aFormIsBusyWhileTheDaemonAsksTheCamera() async throws {
    let daemon = ProvisioningDaemon([(200, twoProfiles)])
    daemon.hold(true)
    let form = try filled(daemon)
    let lookup = Task { await form.lookUp() }
    for _ in 0..<500 where daemon.sent.isEmpty {
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(form.phase == .lookingUp && form.isBusy)
    daemon.hold(false)
    await lookup.value
    #expect(form.phase == .filled(streams: 2) && !form.isBusy)
}

@MainActor @Test func aBusyFormStartsNoOtherRequest() async throws {
    let daemon = ProvisioningDaemon([(200, twoProfiles), (201, garage)])
    daemon.hold(true)
    let told = Told()
    let form = try filled(daemon, told: told)
    let lookup = Task { await form.lookUp() }
    for _ in 0..<500 where daemon.sent.isEmpty {
        try await Task.sleep(for: .milliseconds(2))
    }
    await form.add()
    await form.lookUp()
    #expect(daemon.sent.count == 1 && form.phase == .lookingUp && told.times == 0)
    daemon.hold(false)
    await lookup.value
}

@MainActor @Test func anAddSendsTheFormToTheDaemon() async throws {
    let daemon = ProvisioningDaemon([(201, garage)])
    let form = try filled(daemon)
    form.subUrl = "rtsp://192.0.2.9/sub"
    form.recordsSub = false
    form.usesOnvifPullPoint = true
    await form.add()
    let sent = try #require(daemon.sent.first)
    #expect(sent.method == "POST" && sent.path == "/api/cameras")
    #expect(sent.token == "sentinel-token" && daemon.sent.count == 1)
    let body = try object(sent.body)
    #expect(body["id"] as? String == "cam8" && body["name"] as? String == "Garage")
    #expect(body["rtsp_url"] as? String == "rtsp://192.0.2.9/live")
    #expect(body["sub_url"] as? String == "rtsp://192.0.2.9/sub")
    #expect(body["username"] as? String == "viewer" && body["password"] as? String == password)
    #expect(body["record"] as? [String] == ["main"])
    #expect(body["events"] as? [String] == ["onvif_pull_point"])
}

@MainActor @Test func theBoxesOfTheFormReachTheDaemon() async throws {
    let daemon = ProvisioningDaemon([(201, garage)])
    let form = try filled(daemon)
    form.recordsMain = false
    form.usesDahuaCgi = true
    await form.add()
    let body = try object(try #require(daemon.sent.first).body)
    #expect(body["record"] as? [String] == ["sub"])
    #expect(body["events"] as? [String] == ["dahua_cgi"])
}

@MainActor @Test func anAddedCameraIsShown() async throws {
    let form = try filled(ProvisioningDaemon([(201, garage)]))
    await form.add()
    let camera = Camera(id: "cam8", name: "Garage", provisioned: true, hasAudio: false)
    #expect(form.phase == .added(camera) && !form.isBusy)
}

@MainActor @Test func anAddedCameraIsToldToTheConnectionOnce() async throws {
    let told = Told()
    let form = try filled(ProvisioningDaemon([(201, garage)]), told: told)
    await form.add()
    #expect(told.times == 1)
}

@MainActor @Test func anAddedCameraEndsTheHoldOfItsPassword() async throws {
    let form = try filled(ProvisioningDaemon([(201, garage)]))
    await form.add()
    #expect(form.password.isEmpty)
}

@MainActor @Test func anAddThatTheDaemonRefusesKeepsTheFormForAnotherTry() async throws {
    let told = Told()
    let refused = #"{"error":"a camera with this id exists"}"#
    let form = try filled(ProvisioningDaemon([(409, refused), (201, garage)]), told: told)
    await form.add()
    guard case .refused(.refused(let text)) = form.phase else {
        Issue.record("the phase is \(form.phase)")
        return
    }
    #expect(text.contains("a camera with this id exists"))
    #expect(form.password == password && told.times == 0)
    await form.add()
    #expect(told.times == 1)
}

@MainActor @Test func aFormWithAProblemIsRefusedBeforeAnyRequest() async throws {
    let daemon = ProvisioningDaemon([(201, garage)])
    let told = Told()
    let form = try filled(daemon, told: told)
    form.rtspUrl = "http://192.0.2.9/live"
    await form.add()
    #expect(form.phase == .refused(.form("the RTSP URL must start with rtsp://")))
    #expect(daemon.sent.isEmpty && told.times == 0)
}

@MainActor @Test func anAnswerWithAnotherCameraIsRefused() async throws {
    let told = Told()
    let other = #"{"id":"cam9","name":"Garage","provisioned":true}"#
    let form = try filled(ProvisioningDaemon([(201, other)]), told: told)
    await form.add()
    guard case .refused(.answer) = form.phase else {
        Issue.record("the phase is \(form.phase)")
        return
    }
    #expect(told.times == 0)
}

@MainActor @Test func nothingPrintsThePasswordOfAForm() async throws {
    let refused = #"{"error":"a camera with this id exists"}"#
    let form = try filled(ProvisioningDaemon([(409, refused)]))
    await form.add()
    var dumped = ""
    dump(form, to: &dumped)
    let texts = [
        dumped, String(describing: form), String(reflecting: form), "\(form)",
        String(describing: form.phase), String(reflecting: form.phase),
    ]
    #expect(form.password == password && Mirror(reflecting: form).children.isEmpty)
    for text in texts {
        #expect(!text.contains(password), "\(text)")
    }
}

@Test func aPhaseHasItsWords() {
    let camera = Camera(id: "cam8", name: "Garage", provisioned: true, hasAudio: false)
    #expect(AddCamera.Phase.idle.caption == nil)
    #expect(AddCamera.Phase.lookingUp.caption == "Asking the camera for its streams")
    #expect(
        AddCamera.Phase.filled(streams: 2).caption
            == "2 stream(s) from the profiles of the camera")
    #expect(AddCamera.Phase.adding.caption == "Adding the camera")
    #expect(AddCamera.Phase.added(camera).caption == nil)
    #expect(AddCamera.Phase.refused(.offline).caption == nil)
}
