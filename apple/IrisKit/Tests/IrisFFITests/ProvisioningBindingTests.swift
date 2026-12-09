import Foundation
import IrisFFI
import Testing

/// The origin of these tests.
private func origin() throws -> ApiOrigin {
    try ApiOrigin.parse(text: "https://nvr.example:8443")
}

/// The head of an answer with `status` from the URL of a probe of two seconds.
private func head(_ status: UInt16) -> AnswerHead {
    AnswerHead(
        status: status, contentType: "application/json",
        finalUrl: "https://nvr.example:8443/api/onvif/devices?wait_ms=2000")
}

@Test func aProbeIsAskedWithItsWaitInMilliseconds() throws {
    let request = try origin().discover(waitMs: 2_000)
    #expect(request.url() == "https://nvr.example:8443/api/onvif/devices?wait_ms=2000")
    #expect(request.method() == "GET" && request.body() == nil)
}

@Test func aWaitOutsideTheRangeOfTheDaemonIsRefused() throws {
    #expect(throws: ClientError.Answer(message: "invalid discovery wait")) {
        try origin().discover(waitMs: 499)
    }
}

@Test func theDevicesOfAnAnswerComeWithTheirFields() throws {
    let body = Data(
        """
        [{"endpoint":"urn:uuid:1","host":"192.0.2.10","port":80,"https":false,
          "name":"Front","hardware":"Dome","location":null}]
        """.utf8)
    let found = try origin().checkDiscover(head: head(200), body: body)
    let front = DiscoveredDevice(
        endpoint: "urn:uuid:1", host: "192.0.2.10", port: 80, https: false, name: "Front",
        hardware: "Dome", location: nil)
    #expect(found == [front])
}

@Test func aProbeThatTheDaemonRefusesKeepsItsStatus() throws {
    do {
        _ = try origin().checkDiscover(head: head(403), body: nil)
        Issue.record("a refused probe passed")
    } catch ClientError.Refused(let status, _) {
        #expect(status == 403)
    }
}

/// A password that no text a test captures may hold.
private let password = "a-sentinel-password"

/// The head of an answer with `status` from `path` of the origin.
private func head(_ status: UInt16, at path: String) -> AnswerHead {
    AnswerHead(
        status: status, contentType: "application/json",
        finalUrl: "https://nvr.example:8443" + path)
}

/// The lookup part of a form with no camera picked.
private let typed = LookupFields(
    device: nil, port: 80, https: false, tlsVerify: true, username: "viewer")

/// The form of the camera `cam8`.
private let garage = CameraFields(
    id: "cam8", name: "Garage", username: "viewer", recordMain: true, recordSub: false,
    dahuaCgi: false, onvifPullPoint: true)

/// The JSON object that the body of `request` is.
private func sent(_ request: HttpRequest) throws -> [String: Any] {
    let body = try #require(request.body())
    return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
}

@Test func aLookupCrossesWithTheFormInItsBody() throws {
    let request = try origin().streamUrls(
        fields: typed, rtspUrl: "rtsp://192.0.2.9/live", password: password)
    #expect(request.method() == "POST")
    #expect(request.url() == "https://nvr.example:8443/api/onvif/streams")
    let body = try sent(request)
    #expect(body["host"] as? String == "192.0.2.9" && body["password"] as? String == password)
}

@Test func aFormWithAProblemCrossesAsItsWords() throws {
    let words = "pick a discovered camera or type the camera's RTSP URL first"
    #expect(throws: ClientError.Form(message: words)) {
        try origin().streamUrls(fields: typed, rtspUrl: "", password: password)
    }
}

@Test func theProfilesOfALookupFillTheTwoUrls() throws {
    let body = Data(
        """
        [{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"},
         {"token":"p2","name":"sub","url":"rtsp://192.0.2.9/2"}]
        """.utf8)
    let profiles = try origin().checkStreamUrls(
        head: head(200, at: "/api/onvif/streams"), body: body)
    #expect(profiles.names() == ["main", "sub"])
    #expect(profiles.mainUrl() == "rtsp://192.0.2.9/1")
    #expect(profiles.subUrl() == "rtsp://192.0.2.9/2")
}

@Test func anAddCrossesWithTheFormInItsBody() throws {
    let request = try origin().addCamera(
        fields: garage, rtspUrl: "rtsp://192.0.2.9/1", subUrl: "", password: password)
    #expect(request.method() == "POST")
    #expect(request.url() == "https://nvr.example:8443/api/cameras")
    let body = try sent(request)
    #expect(body["id"] as? String == "cam8" && body["password"] as? String == password)
    #expect(body["record"] as? [String] == ["main"] && body["sub_url"] == nil)
}

@Test func theAnswerOfAnAddGivesTheCamera() throws {
    let body = Data(#"{"id":"cam8","name":"Garage","provisioned":true}"#.utf8)
    let added = try origin().checkAddCamera(
        head: head(201, at: "/api/cameras"), body: body, id: "cam8")
    #expect(added == Camera(id: "cam8", name: "Garage", provisioned: true, hasAudio: false))
}

@Test func aRemovalCrossesAsADeleteWithNoBody() throws {
    let request = try origin().removeCamera(camera: "cam8")
    #expect(request.method() == "DELETE" && request.body() == nil)
    #expect(request.url() == "https://nvr.example:8443/api/cameras/cam8")
    let gone = AnswerHead(status: 204, contentType: nil, finalUrl: request.url())
    try origin().checkRemoveCamera(head: gone, body: nil)
}

@Test func aRemovalThatTheDaemonRefusesKeepsItsStatus() throws {
    do {
        try origin().checkRemoveCamera(head: head(409, at: "/api/cameras/cam8"), body: nil)
        Issue.record("a refused removal passed")
    } catch ClientError.Refused(let status, _) {
        #expect(status == 409)
    }
}

@Test func noRecordOfAFormHasAFieldForASecret() {
    let fields = Set(
        Mirror(reflecting: typed).children.compactMap(\.label)
            + Mirror(reflecting: garage).children.compactMap(\.label))
    #expect(fields.isDisjoint(with: ["password", "rtspUrl", "subUrl"]))
    #expect(fields.contains("username") && fields.contains("recordMain"))
}

@Test func aDiscoveredCameraHasTheLabelOfIrisClient() {
    let device = DiscoveredDevice(
        endpoint: "urn:uuid:1", host: "2001:db8::7", port: 443, https: true, name: nil,
        hardware: "Dome", location: nil)
    #expect(deviceLabel(device: device) == "Dome (https://[2001:db8::7]:443)")
}

@Test func aDefaultPortCrossesToTheOtherScheme() {
    #expect(portForScheme(port: 80, scheme: .https) == 443)
    #expect(portForScheme(port: 443, scheme: .http) == 80)
    #expect(portForScheme(port: 8080, scheme: .https) == 8080)
}
